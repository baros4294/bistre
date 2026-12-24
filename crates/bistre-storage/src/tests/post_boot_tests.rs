//! Tests for unclean crash recovery (`PRAGMA quick_check(1)` + deferred deep check),
//! deferred `task_logs/` pruning, and 7-day periodic integrity verification.

use std::sync::atomic::{AtomicBool, AtomicU8, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Condvar, Mutex, mpsc};
use std::time::Duration;

use bistre_protocol::{BackgroundTaskRecord, BackgroundTaskStatus, NodeRole, ThreadMode};
use tempfile::tempdir;

use crate::boot_snapshot::{KV_BOOTSTRAP_VERSION_KEY, parse_bootstrap_marker};
use crate::durability::{
    FtsSecureDeleteStatus, STORAGE_DETAIL_CORRUPT, StorageErrorKind, append_os_suffix,
    classify_storage_error, enable_fts5_secure_delete, open_writer_connection,
};
use crate::harness_recovery::EventReplayRing;
use crate::maintenance::fts_repair::FtsRepairContext;
use crate::maintenance::post_boot::{
    IntegrityShared, KV_CLEAN_SHUTDOWN_KEY, KV_LAST_FULL_INTEGRITY_CHECK_MS_KEY,
    PERIODIC_INTEGRITY_CHECK_INTERVAL_MS, POST_BOOT_SETTLE_DELAY, PostBootChecks, PostBootContext,
    PostBootSignal, is_wal_absent_or_empty, run_post_boot_pass,
};
use crate::read_pool::{INITIAL_READ_POOL_SIZE, ReadPool};
use crate::{CURRENT_SCHEMA_VERSION, StartupIntegrityMode, StorageHandle};

type TestResult = Result<(), Box<dyn std::error::Error>>;

/// Dropping a dirty database without `shutdown()` leaves `storage.clean_shutdown` cleared so
/// the next `open` runs synchronous `PRAGMA quick_check(1)` and schedules full background
/// `verify_db_integrity` off the single-writer thread.
#[test]
fn unclean_crash_runs_sync_quick_check_and_schedules_background_verify() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("unclean_crash.sqlite");
    {
        let storage = StorageHandle::open(&db_path)?;
        storage.create_thread(None, "BeforeCrash", ThreadMode::Act, None, None)?;
        storage.shutdown()?;
    }
    // Reopen cleanly, mutate the DB (lazily clearing storage.clean_shutdown), and drop without shutdown().
    {
        let storage = StorageHandle::open(&db_path)?;
        assert_eq!(
            storage.startup_integrity_mode(),
            StartupIntegrityMode::CleanFastPath
        );
        storage.set_kv_meta("dirty.write".to_owned(), "1".to_owned())?;
        assert_eq!(storage.get_kv_meta(KV_CLEAN_SHUTDOWN_KEY)?, None);
        drop(storage);
    }

    let recovered = StorageHandle::open(&db_path)?;
    assert_eq!(
        recovered.startup_integrity_mode(),
        StartupIntegrityMode::UncleanQuickCheck
    );
    recovered.flush_post_boot_maintenance();
    assert!(
        recovered.bootstrap_integrity_verified(),
        "deferred full verify_db_integrity must complete after unclean recovery"
    );
    assert!(recovered.background_integrity_fault().is_none());
    assert!(
        recovered
            .get_kv_meta(KV_LAST_FULL_INTEGRITY_CHECK_MS_KEY)?
            .is_some()
    );
    recovered.shutdown()?;
    Ok(())
}

/// On an unclean restart where an FK violation exists, `PRAGMA quick_check(1)` succeeds at open
/// and the deferred read-only `verify_db_integrity` detects the violation and emits a typed
/// `StorageCorrupt` diagnostic signal.
#[test]
fn unclean_recovery_deferred_check_emits_storage_corrupt_on_fk_violation() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("unclean_fk_corrupt.sqlite");
    {
        let storage = StorageHandle::open(&db_path)?;
        storage.shutdown()?;
    }
    {
        let conn = open_writer_connection(&db_path, false)?;
        conn.pragma_update(None, "foreign_keys", "OFF")?;
        conn.execute(
            "DELETE FROM kv_meta WHERE key IN (?1, ?2)",
            [KV_CLEAN_SHUTDOWN_KEY, KV_LAST_FULL_INTEGRITY_CHECK_MS_KEY],
        )?;
        conn.execute(
            "INSERT INTO nodes (id, thread_id, parent_id, role, content, created_at_ms)
             VALUES ('orphan_node', 'missing_thread', NULL, 'user', 'bad', 1)",
            [],
        )?;
    }

    let storage = StorageHandle::open(&db_path)?;
    assert_eq!(
        storage.startup_integrity_mode(),
        StartupIntegrityMode::UncleanQuickCheck
    );
    let listener_hits = Arc::new(AtomicUsize::new(0));
    let hits_clone = Arc::clone(&listener_hits);
    storage.set_integrity_fault_listener(Arc::new(move |err| {
        if classify_storage_error(err) == StorageErrorKind::StorageCorrupt {
            hits_clone.fetch_add(1, Ordering::AcqRel);
        }
    }));
    storage.flush_post_boot_maintenance();

    assert!(!storage.bootstrap_integrity_verified());
    assert_eq!(
        storage.get_kv_meta(KV_LAST_FULL_INTEGRITY_CHECK_MS_KEY)?,
        None,
        "failed deferred integrity check must not record a verified timestamp"
    );
    let fault = storage
        .background_integrity_fault()
        .ok_or("expected deferred StorageCorrupt fault")?;
    assert_eq!(
        classify_storage_error(&fault),
        StorageErrorKind::StorageCorrupt
    );
    assert_eq!(listener_hits.load(Ordering::Acquire), 1);
    let events = storage.replay_live_events_after(0, 10)?;
    assert_eq!(events.len(), 1);
    assert_eq!(
        events.first().map(|ev| ev.cursor),
        Some(1),
        "integrity fault event must be emitted at cursor 1"
    );
    storage.shutdown()?;
    Ok(())
}

/// Orphaned files in `task_logs/` are preserved when `StorageHandle::open` returns and pruned
/// by the deferred post-boot pass while keeping logs referenced by `background_tasks`.
#[test]
fn deferred_post_boot_pass_prunes_orphaned_task_logs_without_blocking_open() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("deferred_logs.sqlite");
    let keep_task_id = "task_keep_1";
    {
        let storage = StorageHandle::open(&db_path)?;
        let thread = storage.create_thread(None, "Logs", ThreadMode::Act, None, None)?;
        storage.append_node(
            thread.id.clone(),
            None,
            NodeRole::User,
            "seed".to_owned(),
            None,
        )?;
        storage.upsert_background_task(BackgroundTaskRecord {
            id: keep_task_id.to_owned(),
            thread_id: thread.id,
            run_id: None,
            label: "keep".to_owned(),
            command: "echo hi".to_owned(),
            status: BackgroundTaskStatus::Completed,
            is_daemon: false,
            exit_code: Some(0),
            output_tail: String::new(),
            output_overflow_path: None,
            started_at_ms: 1,
            finished_at_ms: Some(2),
        })?;
        storage.shutdown()?;
    }

    let log_dir = dir.path().join("task_logs");
    std::fs::create_dir_all(&log_dir)?;
    let keep_path = log_dir.join(format!("{keep_task_id}.log"));
    let orphan_a = log_dir.join("orphan_a.log");
    let orphan_b = log_dir.join("orphan_b.log");
    bistre_protocol::atomic_write_bytes(&keep_path, b"live")?;
    bistre_protocol::atomic_write_bytes(&orphan_a, b"stale a")?;
    bistre_protocol::atomic_write_bytes(&orphan_b, b"stale b")?;

    let storage = StorageHandle::open(&db_path)?;
    assert!(
        std::fs::symlink_metadata(&orphan_a).is_ok()
            && std::fs::symlink_metadata(&orphan_b).is_ok(),
        "StorageHandle::open must not block on synchronous task_logs cleanup"
    );
    storage.flush_post_boot_maintenance();
    assert!(
        std::fs::symlink_metadata(&keep_path).is_ok(),
        "referenced task log must be preserved"
    );
    assert!(
        std::fs::symlink_metadata(&orphan_a).is_err()
            && std::fs::symlink_metadata(&orphan_b).is_err(),
        "deferred post-boot pass must remove orphaned task logs"
    );
    assert!(
        !storage.bootstrap_integrity_verified(),
        "clean restart with fresh timestamp must not run deferred verify_db_integrity"
    );
    assert_eq!(
        storage.get_kv_meta(KV_CLEAN_SHUTDOWN_KEY)?,
        Some("1".to_owned()),
        "log-only post-boot pass must not write kv_meta or clear storage.clean_shutdown"
    );
    storage.shutdown()?;
    Ok(())
}

/// Clean restarts whose `storage.last_full_integrity_check_ms` is older than 7 days still open
/// on the O(1) clean fast path and run full `verify_db_integrity` in the post-boot background pass.
#[test]
fn stale_seven_day_timestamp_triggers_deferred_periodic_integrity_check() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("periodic_check.sqlite");
    let stale_ts = 1_000_i64;
    {
        let storage = StorageHandle::open(&db_path)?;
        storage.set_kv_meta(
            KV_LAST_FULL_INTEGRITY_CHECK_MS_KEY.to_owned(),
            stale_ts.to_string(),
        )?;
        storage.shutdown()?;
    }

    let reopened = StorageHandle::open(&db_path)?;
    assert_eq!(
        reopened.startup_integrity_mode(),
        StartupIntegrityMode::CleanFastPath
    );
    assert!(!reopened.bootstrap_integrity_verified());
    reopened.flush_post_boot_maintenance();
    assert!(
        reopened.bootstrap_integrity_verified(),
        "stale 7-day timestamp must run deferred full verify_db_integrity"
    );
    let refreshed: i64 = reopened
        .get_kv_meta(KV_LAST_FULL_INTEGRITY_CHECK_MS_KEY)?
        .ok_or("missing refreshed timestamp")?
        .parse()?;
    assert_eq!(
        PERIODIC_INTEGRITY_CHECK_INTERVAL_MS, 604_800_000,
        "periodic integrity cadence must equal exactly 7 days in milliseconds"
    );
    assert!(
        refreshed >= stale_ts + PERIODIC_INTEGRITY_CHECK_INTERVAL_MS,
        "deferred check must refresh storage.last_full_integrity_check_ms"
    );
    reopened.shutdown()?;
    Ok(())
}

/// `enable_fts5_secure_delete` performs zero SQLite writes when FTS5 configs already match
/// (`nodes_fts = 1`, `nodes_fts_tri = 0`) and repairs either table when its config drifts.
#[test]
fn enable_fts5_secure_delete_skips_matching_writes_and_repairs_drift() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("fts_secure_delete.sqlite");
    {
        let storage = StorageHandle::open(&db_path)?;
        storage.shutdown()?;
    }

    let conn = open_writer_connection(&db_path, false)?;
    let before = conn.total_changes();
    let status = enable_fts5_secure_delete(&conn)?;
    assert!(status.nodes_word && status.nodes_cjk && status.memory_entries);
    assert_eq!(
        conn.total_changes(),
        before,
        "matching FTS5 secure-delete config must perform zero writes"
    );

    conn.execute(
        "INSERT INTO nodes_fts(nodes_fts, rank) VALUES('secure-delete', 0)",
        [],
    )?;
    conn.execute(
        "INSERT INTO nodes_fts_tri(nodes_fts_tri, rank) VALUES('secure-delete', 1)",
        [],
    )?;
    let repaired = enable_fts5_secure_delete(&conn)?;
    assert!(repaired.nodes_word && repaired.memory_entries);
    let word_val: i64 = conn.query_row(
        "SELECT v FROM nodes_fts_config WHERE k = 'secure-delete'",
        [],
        |r| r.get(0),
    )?;
    let tri_val: i64 = conn.query_row(
        "SELECT v FROM nodes_fts_tri_config WHERE k = 'secure-delete'",
        [],
        |r| r.get(0),
    )?;
    assert_eq!(word_val, 1);
    assert_eq!(tri_val, 0);
    Ok(())
}

/// Dropping `StorageHandle` without `shutdown()` must cancel and join the pending post-boot
/// maintenance thread before returning so deferred cleanup cannot race after handle drop.
#[test]
fn dropping_storage_handle_cancels_pending_post_boot_maintenance() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("drop_cancels_post_boot.sqlite");
    {
        let storage = StorageHandle::open(&db_path)?;
        storage.shutdown()?;
    }

    let log_dir = dir.path().join("task_logs");
    std::fs::create_dir_all(&log_dir)?;
    let orphan = log_dir.join("orphan_drop_cancel.log");
    bistre_protocol::atomic_write_bytes(&orphan, b"stale")?;

    let storage = StorageHandle::open(&db_path)?;
    // Allow the post-boot worker thread to enter wait_timeout_while before cancelling;
    // if the settle wait predicate were inverted, cleanup would run immediately here.
    std::thread::park_timeout(Duration::from_millis(50));
    drop(storage);

    std::thread::park_timeout(POST_BOOT_SETTLE_DELAY + Duration::from_millis(150));
    assert!(
        std::fs::symlink_metadata(&orphan).is_ok(),
        "dropping StorageHandle must cancel pending post-boot cleanup"
    );
    Ok(())
}

/// `is_wal_absent_or_empty` returns `true` when `<db>-wal` is absent or 0 bytes, and `false`
/// when `<db>-wal` has non-zero length.
#[test]
fn is_wal_absent_or_empty_distinguishes_absent_empty_and_nonempty_wal() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("wal_check.sqlite");
    let wal_path = append_os_suffix(&db_path, "-wal");

    assert!(is_wal_absent_or_empty(&db_path));

    bistre_protocol::atomic_write_bytes(&wal_path, b"")?;
    assert!(is_wal_absent_or_empty(&db_path));

    bistre_protocol::atomic_write_bytes(&wal_path, b"uncheckpointed")?;
    assert!(!is_wal_absent_or_empty(&db_path));
    Ok(())
}

/// Clean restarts fail closed with `sqlite_corrupt_truncated` when the database file on disk
/// is shorter than `page_count * page_size`.
#[test]
fn clean_fast_path_rejects_truncated_database_file() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("truncated_clean.sqlite");
    {
        let storage = StorageHandle::open(&db_path)?;
        let thread = storage.create_thread(None, "Truncate", ThreadMode::Act, None, None)?;
        let payload = "x".repeat(1024);
        for _ in 0..32 {
            storage.append_node(
                thread.id.clone(),
                None,
                NodeRole::User,
                payload.clone(),
                None,
            )?;
        }
        storage.shutdown()?;
    }

    let original_len = std::fs::metadata(&db_path)?.len();
    assert!(original_len > 8192);
    let file = std::fs::OpenOptions::new().write(true).open(&db_path)?;
    file.set_len(original_len - 512)?;
    drop(file);

    let Err(err) = StorageHandle::open(&db_path) else {
        return Err("expected truncated clean DB open to fail closed".into());
    };
    assert_eq!(
        classify_storage_error(&err),
        StorageErrorKind::StorageCorrupt
    );
    assert_eq!(
        err.detail_code.as_deref(),
        Some(format!("{STORAGE_DETAIL_CORRUPT}_truncated").as_str())
    );
    Ok(())
}

/// `shutdown_with_clean(false)` clears `storage.clean_shutdown` even when no writes occurred
/// since a clean reopen, so the next launch runs `UncleanQuickCheck`.
#[test]
fn shutdown_with_clean_false_clears_marker_and_forces_unclean_recovery() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("unclean_explicit.sqlite");
    let stamp = crate::maintenance::clean_boot::stamp_path(&db_path);
    {
        let storage = StorageHandle::open(&db_path)?;
        storage.create_thread(None, "Seed", ThreadMode::Act, None, None)?;
        storage.shutdown()?;
    }
    assert!(std::fs::symlink_metadata(&stamp).is_ok());
    {
        let storage = StorageHandle::open(&db_path)?;
        assert_eq!(
            storage.startup_integrity_mode(),
            StartupIntegrityMode::CleanFastPath
        );
        assert_eq!(
            storage.get_kv_meta(KV_CLEAN_SHUTDOWN_KEY)?,
            Some("1".to_owned())
        );
        storage.shutdown_with_clean(false)?;
    }
    assert!(
        std::fs::symlink_metadata(&stamp).is_err(),
        "shutdown_with_clean(false) must remove the clean-boot stamp"
    );

    let reopened = StorageHandle::open(&db_path)?;
    assert_eq!(
        reopened.startup_integrity_mode(),
        StartupIntegrityMode::UncleanQuickCheck
    );
    assert_eq!(reopened.get_kv_meta(KV_CLEAN_SHUTDOWN_KEY)?, None);
    reopened.shutdown()?;
    Ok(())
}

/// Post-boot maintenance checks out a `PooledReader` so `ReadPool::quiesce()` and
/// `wal_checkpoint(TRUNCATE)` coordinate cleanly without failing with `StorageBusy`.
#[test]
fn post_boot_uses_pooled_reader_and_allows_concurrent_quiesce_and_wal_truncate() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("post_boot_pool.sqlite");
    {
        let storage = StorageHandle::open(&db_path)?;
        storage.create_thread(None, "Seed", ThreadMode::Act, None, None)?;
        storage.shutdown()?;
    }
    // Trigger unclean recovery so deferred post-boot runs verify_db_integrity.
    {
        let storage = StorageHandle::open(&db_path)?;
        storage.set_kv_meta("dirty.pool".to_owned(), "1".to_owned())?;
        drop(storage);
    }

    let storage = StorageHandle::open(&db_path)?;
    assert_eq!(
        storage.startup_integrity_mode(),
        StartupIntegrityMode::UncleanQuickCheck
    );
    let quiesce = storage.quiesce_read_pool();
    let bg = Arc::clone(&storage);
    let handle = std::thread::spawn(move || {
        bg.flush_post_boot_maintenance();
    });
    // While quiesced, post-boot must block on ReadPool::checkout() rather than bypassing the pool.
    std::thread::park_timeout(Duration::from_millis(60));
    assert!(
        !storage.bootstrap_integrity_verified(),
        "post-boot must wait for ReadPool::quiesce instead of opening an unpooled connection"
    );
    drop(quiesce);
    assert!(handle.join().is_ok());
    assert!(storage.bootstrap_integrity_verified());

    // Subsequent WAL truncation succeeds cleanly without StorageBusy.
    let stats = storage.reclaim_storage()?;
    assert_eq!(stats.busy, 0);
    storage.shutdown()?;
    Ok(())
}

/// `run_post_boot_pass` returns early before opening a read-only connection when neither
/// `task_logs/` nor `fts_check` is active, even when the pass is not cancelled.
#[test]
fn post_boot_pass_skips_when_idle() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("skip_post_boot.sqlite");
    {
        let storage = StorageHandle::open(&db_path)?;
        storage.shutdown()?;
    }

    let read_pool = ReadPool::new(db_path.clone());
    let signal = (Mutex::new(PostBootSignal::RunNow), Condvar::new());
    let (writer_tx, _writer_rx) = mpsc::sync_channel(4);
    let shared = IntegrityShared {
        verified: AtomicBool::new(false),
        fault: Mutex::new(None),
        listener: Mutex::new(None),
        event_ring: Arc::new(EventReplayRing::default()),
        latest_cursor: Arc::new(AtomicU64::new(0)),
    };
    let fts_repair = FtsRepairContext {
        fts_stale: Arc::new(AtomicBool::new(false)),
        fts_secure_delete: Arc::new(AtomicU8::new(0)),
        repair_deadline: Arc::new(Mutex::new(None)),
    };
    let ctx = PostBootContext {
        db_path,
        read_pool,
        writer_tx,
        fts_repair,
    };
    run_post_boot_pass(
        &signal,
        &ctx,
        PostBootChecks {
            deferred_integrity: true,
            fts_check: false,
            harden_sidecars: false,
        },
        &shared,
    );
    assert!(
        !shared.verified.load(Ordering::Acquire),
        "post-boot pass must return early when task_logs is absent and fts_check is false"
    );
    Ok(())
}

/// Clean-shutdown `StorageHandle::open` opens zero `ReadPool` connections synchronously,
/// performs zero SQLite writes (WAL stays absent/empty), and warms `INITIAL_READ_POOL_SIZE`
/// idle readers asynchronously during post-boot maintenance.
#[test]
fn clean_boot_lazy_pool_rewarm() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("clean_lazy_pool.sqlite");
    {
        let storage = StorageHandle::open(&db_path)?;
        storage.create_thread(None, "Warmup", ThreadMode::Act, None, None)?;
        storage.shutdown()?;
    }
    assert!(is_wal_absent_or_empty(&db_path));
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&db_path, std::fs::Permissions::from_mode(0o644))?;
    }

    let reopened = StorageHandle::open(&db_path)?;
    assert_eq!(
        reopened.startup_integrity_mode(),
        StartupIntegrityMode::CleanFastPath
    );
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(
            std::fs::metadata(&db_path)?.permissions().mode() & 0o777,
            0o644,
            "clean steady-state open must defer sidecar permission hardening to post-boot"
        );
    }
    assert_eq!(
        reopened.read_pool.counts(),
        (0, 0),
        "clean open must not open pooled readers synchronously"
    );
    assert!(
        is_wal_absent_or_empty(&db_path),
        "clean open must not write WAL frames when bootstrap_version matches"
    );
    reopened.flush_post_boot_maintenance();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(
            std::fs::metadata(&db_path)?.permissions().mode() & 0o777,
            0o600,
            "post-boot maintenance must harden SQLite sidecar permissions to 0o600"
        );
    }
    assert_eq!(
        reopened.read_pool.counts(),
        (INITIAL_READ_POOL_SIZE, 0),
        "post-boot maintenance must asynchronously rewarm idle readers"
    );
    assert_eq!(
        reopened.get_kv_meta(KV_BOOTSTRAP_VERSION_KEY)?,
        Some(format!("{CURRENT_SCHEMA_VERSION}:7"))
    );
    reopened.shutdown()?;
    Ok(())
}

/// Missing or outdated `storage.bootstrap_version` re-runs full bootstrap (including FTS5
/// `secure-delete` repair) and persists the verified marker; marker parsing validates version
/// and status bitmasks strictly.
#[test]
fn bootstrap_version_gate_repairs_drift() -> TestResult {
    for bits in 0..=7_u8 {
        let status = FtsSecureDeleteStatus::from_bits(bits);
        let encoded = format!("{CURRENT_SCHEMA_VERSION}:{bits}");
        assert_eq!(
            parse_bootstrap_marker(&encoded),
            Some((CURRENT_SCHEMA_VERSION, status))
        );
    }
    assert_eq!(parse_bootstrap_marker("24"), None);
    assert_eq!(parse_bootstrap_marker("24:8"), None);
    assert_eq!(parse_bootstrap_marker("bad:7"), None);

    let dir = tempdir()?;
    let db_path = dir.path().join("bootstrap_gate.sqlite");
    {
        let storage = StorageHandle::open(&db_path)?;
        storage.shutdown()?;
    }
    {
        let conn = open_writer_connection(&db_path, false)?;
        conn.execute(
            "INSERT INTO nodes_fts(nodes_fts, rank) VALUES('secure-delete', 0)",
            [],
        )?;
        conn.execute(
            "UPDATE kv_meta SET value = '23:7' WHERE key = ?1",
            [KV_BOOTSTRAP_VERSION_KEY],
        )?;
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&db_path, std::fs::Permissions::from_mode(0o644))?;
    }

    let reopened = StorageHandle::open(&db_path)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(
            std::fs::metadata(&db_path)?.permissions().mode() & 0o777,
            0o600,
            "bootstrap open must harden SQLite sidecar permissions synchronously"
        );
    }
    assert_eq!(
        reopened.get_kv_meta(KV_BOOTSTRAP_VERSION_KEY)?,
        Some(format!("{CURRENT_SCHEMA_VERSION}:7"))
    );
    let reader = reopened.open_reader()?;
    let word_val: i64 = reader.query_row(
        "SELECT v FROM nodes_fts_config WHERE k = 'secure-delete'",
        [],
        |r| r.get(0),
    )?;
    assert_eq!(word_val, 1);
    drop(reader);
    reopened.shutdown()?;
    Ok(())
}

/// Clean-shutdown stamp is emitted on `shutdown()`, preserved across read-only restarts,
/// safely ignored when corrupted, and invalidated by external SQLite writes to `kv_meta`.
#[test]
fn clean_boot_stamp_rejects_tamper() -> TestResult {
    let dir = tempdir()?;
    let db_path = dir.path().join("clean_stamp.sqlite");
    let stamp = crate::maintenance::clean_boot::stamp_path(&db_path);
    {
        let storage = StorageHandle::open(&db_path)?;
        storage.create_thread(None, "Stamp", ThreadMode::Act, None, None)?;
        storage.shutdown()?;
    }
    assert!(std::fs::symlink_metadata(&stamp).is_ok());

    // Read-only clean open + shutdown preserves the stamp without writing WAL frames.
    {
        let storage = StorageHandle::open(&db_path)?;
        assert_eq!(
            storage.startup_integrity_mode(),
            StartupIntegrityMode::CleanFastPath
        );
        assert_eq!(storage.health()?.thread_count, 1);
        let stats = storage.shutdown()?;
        assert_eq!(stats.busy, 0);
        assert_eq!(stats.log_frames, 0);
    }
    assert!(std::fs::symlink_metadata(&stamp).is_ok());

    // Corrupted stamp falls back safely to full open without error.
    bistre_protocol::atomic_write_bytes(&stamp, b"corrupt")?;
    {
        let storage = StorageHandle::open(&db_path)?;
        assert_eq!(
            storage.startup_integrity_mode(),
            StartupIntegrityMode::CleanFastPath
        );
        storage.shutdown()?;
    }

    // External WAL write clearing storage.clean_shutdown changes kv_meta leaf digest,
    // forcing fallback to UncleanQuickCheck even when the old stamp file remains on disk.
    {
        let conn = open_writer_connection(&db_path, false)?;
        conn.execute(
            "DELETE FROM kv_meta WHERE key = ?1",
            [KV_CLEAN_SHUTDOWN_KEY],
        )?;
    }
    let reopened = StorageHandle::open(&db_path)?;
    assert_eq!(
        reopened.startup_integrity_mode(),
        StartupIntegrityMode::UncleanQuickCheck
    );
    reopened.shutdown()?;
    assert!(std::fs::symlink_metadata(&stamp).is_ok());
    assert!(
        reopened.shutdown().is_err(),
        "second shutdown after writer exit must return an error"
    );
    assert!(
        std::fs::symlink_metadata(&stamp).is_err(),
        "failed shutdown must remove any existing clean-boot stamp"
    );
    Ok(())
}
