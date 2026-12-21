//! Tests for unclean crash recovery (`PRAGMA quick_check(1)` + deferred deep check),
//! deferred `task_logs/` pruning, and 7-day periodic integrity verification.

use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};

use bistre_protocol::{BackgroundTaskRecord, BackgroundTaskStatus, NodeRole, ThreadMode};
use tempfile::tempdir;

use crate::durability::{StorageErrorKind, classify_storage_error, open_writer_connection};
use crate::maintenance::post_boot::{
    KV_CLEAN_SHUTDOWN_KEY, KV_LAST_FULL_INTEGRITY_CHECK_MS_KEY,
    PERIODIC_INTEGRITY_CHECK_INTERVAL_MS,
};
use crate::{StartupIntegrityMode, StorageHandle};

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
            "DELETE FROM kv_meta WHERE key = ?1",
            [KV_CLEAN_SHUTDOWN_KEY],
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
    let fault = storage
        .background_integrity_fault()
        .ok_or("expected deferred StorageCorrupt fault")?;
    assert_eq!(
        classify_storage_error(&fault),
        StorageErrorKind::StorageCorrupt
    );
    assert_eq!(listener_hits.load(Ordering::Acquire), 1);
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
    assert!(
        refreshed >= stale_ts + PERIODIC_INTEGRITY_CHECK_INTERVAL_MS,
        "deferred check must refresh storage.last_full_integrity_check_ms"
    );
    reopened.shutdown()?;
    Ok(())
}
