//! Unit and integration tests for validated SQLite database restore.

use super::super::*;

#[test]
fn restore_database_replaces_live_data_and_writes_safety_snapshot()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let db_path = dir.path().join("bistre.sqlite");
    let storage = StorageHandle::open(&db_path)?;

    let t1 = storage.create_thread(None, "Before Backup", ThreadMode::Act, None, None)?;
    storage.append_node(
        t1.id.clone(),
        None,
        NodeRole::User,
        "saved message".to_owned(),
        None,
    )?;

    let backup_path = dir.path().join("backup.sqlite3");
    storage.backup_database(&backup_path)?;

    let t2 = storage.create_thread(None, "After Backup", ThreadMode::Act, None, None)?;
    storage.append_node(
        t2.id.clone(),
        None,
        NodeRole::User,
        "newer message".to_owned(),
        None,
    )?;
    assert_eq!(storage.list_threads(None)?.len(), 2);

    let report = storage.restore_database(&backup_path)?;
    assert_eq!(report.schema_version, CURRENT_SCHEMA_VERSION);
    assert_eq!(report.thread_count, 1);
    assert!(
        std::fs::symlink_metadata(&report.safety_backup_path).is_ok(),
        "pre-restore safety snapshot must exist"
    );

    let threads = storage.list_threads(None)?;
    assert_eq!(threads.len(), 1);
    assert_eq!(
        threads.first().map(|t| t.title.as_str()),
        Some("Before Backup")
    );
    let nodes = storage.list_nodes(&t1.id)?;
    assert_eq!(nodes.len(), 1);
    assert_eq!(
        nodes.first().map(|n| n.content.as_str()),
        Some("saved message")
    );
    Ok(())
}

#[test]
fn restore_rejects_corrupt_non_sqlite_and_future_schema_without_altering_live_db()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let db_path = dir.path().join("bistre.sqlite");
    let storage = StorageHandle::open(&db_path)?;
    let live_thread = storage.create_thread(None, "Live Thread", ThreadMode::Act, None, None)?;

    // 1. Non-SQLite file
    let bad_file = dir.path().join("not-a-db.sqlite3");
    bistre_protocol::atomic_write_bytes(&bad_file, &[b'X'; 512])?;
    assert!(storage.restore_database(&bad_file).is_err());

    // 2. Empty non-Bistre SQLite DB (user_version == 0)
    let empty_sqlite = dir.path().join("empty.sqlite3");
    let empty_conn = Connection::open(&empty_sqlite)?;
    empty_conn.execute_batch("CREATE TABLE random_stuff (id INTEGER PRIMARY KEY);")?;
    drop(empty_conn);
    assert!(storage.restore_database(&empty_sqlite).is_err());

    // 3. Future-schema backup (user_version > CURRENT_SCHEMA_VERSION)
    let future_backup = dir.path().join("future.sqlite3");
    storage.backup_database(&future_backup)?;
    let future_conn = Connection::open(&future_backup)?;
    future_conn.pragma_update(None, "user_version", CURRENT_SCHEMA_VERSION + 5)?;
    drop(future_conn);
    let future_err = storage.restore_database(&future_backup);
    assert!(future_err.is_err());
    if let Err(err) = future_err {
        assert!(
            err.detail_code
                .as_deref()
                .is_some_and(|code| code.starts_with(STORAGE_DETAIL_DOWNGRADE_UNSUPPORTED))
        );
    }

    // Active database remains completely intact.
    let threads = storage.list_threads(None)?;
    assert_eq!(threads.len(), 1);
    assert_eq!(
        threads.first().map(|t| t.id.as_str()),
        Some(live_thread.id.as_str())
    );
    Ok(())
}

#[test]
fn restore_migrates_older_schema_backup_additively() -> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let db_path = dir.path().join("bistre.sqlite");
    let storage = StorageHandle::open(&db_path)?;
    let thread = storage.create_thread(None, "Migrated Thread", ThreadMode::Act, None, None)?;

    let older_backup = dir.path().join("older.sqlite3");
    storage.backup_database(&older_backup)?;
    // Simulate an older schema version (CURRENT_SCHEMA_VERSION - 1) so restore runs additive migrations.
    let conn = Connection::open(&older_backup)?;
    conn.pragma_update(None, "user_version", CURRENT_SCHEMA_VERSION - 1)?;
    drop(conn);

    storage.delete_thread(thread.id.clone())?;
    assert_eq!(storage.list_threads(None)?.len(), 0);

    let report = storage.restore_database(&older_backup)?;
    assert_eq!(report.schema_version, CURRENT_SCHEMA_VERSION);
    assert_eq!(storage.list_threads(None)?.len(), 1);
    Ok(())
}

#[test]
fn restore_validates_missing_directory_non_bistre_and_size_bounds()
-> Result<(), Box<dyn std::error::Error>> {
    assert_eq!(restore::MAX_RESTORE_DB_BYTES, 536_870_912);
    let Err(too_small) = restore::check_restore_size_bounds(99, 1000) else {
        return Err("99-byte file must fail".into());
    };
    assert_eq!(
        too_small.detail_code.as_deref(),
        Some("restore_invalid_sqlite_file")
    );
    assert!(restore::check_restore_size_bounds(100, 1000).is_ok());
    assert!(restore::check_restore_size_bounds(1000, 1000).is_ok());
    let Err(too_large_one) = restore::check_restore_size_bounds(1001, 1000) else {
        return Err("1001-byte file must fail".into());
    };
    assert_eq!(
        too_large_one.detail_code.as_deref(),
        Some("restore_file_too_large")
    );
    assert!(restore::check_restore_size_bounds(1002, 1000).is_err());

    let dir = tempfile::tempdir()?;
    let db_path = dir.path().join("bistre.sqlite");
    let storage = StorageHandle::open(&db_path)?;

    let Err(missing_err) = storage.restore_database(&dir.path().join("missing.sqlite3")) else {
        return Err("missing file must fail".into());
    };
    assert_eq!(missing_err.key, DiagnosticKey::StorageNotFound);

    let Err(dir_err) = storage.restore_database(dir.path()) else {
        return Err("directory must fail".into());
    };
    assert_eq!(dir_err.key, DiagnosticKey::InvalidInput);
    assert_eq!(
        dir_err.detail_code.as_deref(),
        Some("restore_source_not_regular_file")
    );

    let non_bistre = dir.path().join("non-bistre-v1.sqlite3");
    let conn = Connection::open(&non_bistre)?;
    conn.pragma_update(None, "user_version", 1_u32)?;
    conn.execute_batch("CREATE TABLE unrelated (id INTEGER PRIMARY KEY);")?;
    drop(conn);
    let Err(non_bistre_err) = storage.restore_database(&non_bistre) else {
        return Err("non-Bistre DB with user_version=1 must fail".into());
    };
    assert_eq!(non_bistre_err.key, DiagnosticKey::InvalidInput);
    assert_eq!(
        non_bistre_err.detail_code.as_deref(),
        Some("restore_not_bistre_db")
    );
    Ok(())
}

#[test]
fn restore_cancels_post_boot_and_clears_forensic_scrub_deadline()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let db_path = dir.path().join("bistre.sqlite");
    let backup_path = dir.path().join("backup.sqlite3");
    {
        let storage = StorageHandle::open(&db_path)?;
        storage.create_thread(None, "Saved", ThreadMode::Act, None, None)?;
        storage.backup_database(&backup_path)?;
        storage.shutdown()?;
    }

    let log_dir = dir.path().join("task_logs");
    std::fs::create_dir_all(&log_dir)?;
    let orphan = log_dir.join("orphan_restore_cancel.log");
    bistre_protocol::atomic_write_bytes(&orphan, b"stale")?;

    let storage = StorageHandle::open(&db_path)?;
    *lock_or_recover(&storage.forensic_scrub_deadline, "forensic_scrub_deadline") =
        Some(Instant::now() + std::time::Duration::from_secs(60));

    let report = storage.restore_database(&backup_path)?;
    assert_eq!(report.thread_count, 1);
    assert!(
        lock_or_recover(&storage.forensic_scrub_deadline, "forensic_scrub_deadline").is_none(),
        "restore_database must clear pending forensic_scrub_deadline"
    );

    std::thread::park_timeout(
        post_boot::POST_BOOT_SETTLE_DELAY + std::time::Duration::from_millis(120),
    );
    assert!(
        std::fs::symlink_metadata(&orphan).is_ok(),
        "restore_database must cancel and join post-boot maintenance before it prunes logs"
    );
    storage.shutdown()?;
    Ok(())
}

#[test]
fn verify_integrity_now_blocks_while_read_pool_is_quiesced()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let db_path = dir.path().join("bistre.sqlite");
    let backup_path = dir.path().join("backup.sqlite3");
    let storage = StorageHandle::open(&db_path)?;
    storage.create_thread(None, "Initial", ThreadMode::Act, None, None)?;
    storage.backup_database(&backup_path)?;

    let quiesce = storage.quiesce_read_pool();
    let (done_tx, done_rx) = mpsc::sync_channel(1);
    let storage_bg = Arc::clone(&storage);
    let verifier = std::thread::spawn(move || {
        let res = storage_bg.verify_integrity_now();
        if done_tx.send(res).is_err() {
            tracing::debug!("verifier receiver dropped");
        }
    });

    assert!(
        matches!(
            done_rx.recv_timeout(std::time::Duration::from_millis(60)),
            Err(mpsc::RecvTimeoutError::Timeout)
        ),
        "verify_integrity_now must wait for ReadPool::quiesce before opening db_path"
    );
    drop(quiesce);

    let verify_res = done_rx.recv_timeout(std::time::Duration::from_secs(5))?;
    assert!(verify_res.is_ok());
    assert!(verifier.join().is_ok());
    assert!(storage.bootstrap_integrity_verified());

    // Concurrent restore and explicit integrity check both complete cleanly.
    let storage_concurrent = Arc::clone(&storage);
    let concurrent_verifier = std::thread::spawn(move || storage_concurrent.verify_integrity_now());
    let report = storage.restore_database(&backup_path)?;
    assert_eq!(report.thread_count, 1);
    let concurrent_res = concurrent_verifier
        .join()
        .map_err(|_| "concurrent verifier panicked")?;
    assert!(concurrent_res.is_ok());
    storage.shutdown()?;
    Ok(())
}

#[test]
fn swap_rename_failure_rolls_back_and_keeps_writer_operational()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let db_path = dir.path().join("bistre.sqlite");
    let backup_path = dir.path().join("backup.sqlite3");
    let storage = StorageHandle::open(&db_path)?;
    storage.create_thread(None, "Backup State", ThreadMode::Act, None, None)?;
    storage.backup_database(&backup_path)?;
    storage.create_thread(None, "Original Live State", ThreadMode::Act, None, None)?;

    let staged = restore::stage_and_validate_backup_with_kv(&backup_path, &db_path, &[])?;
    let quiesce = storage.read_pool.quiesce();
    storage.read_pool.drain_idle();
    let target_path = db_path.clone();
    let swap_res = storage.write_conn_slot(move |writer_conn| {
        restore::swap_live_database_with_rename(writer_conn, &target_path, staged, |_, _, _| {
            Err(std::io::Error::other("injected rename failure"))
        })
    });
    drop(quiesce);

    let Err(err) = swap_res else {
        return Err("injected rename failure must return Err".into());
    };
    assert_eq!(err.key, DiagnosticKey::StorageIoError);
    assert_eq!(err.detail_code.as_deref(), Some("restore_swap_rename"));
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt as _;
        let mode = std::fs::metadata(&db_path)?.permissions().mode() & 0o777;
        assert_eq!(mode, 0o600, "rolled-back database must retain 0o600 mode");
    }
    let tmp_leftovers: Vec<_> = std::fs::read_dir(dir.path())?
        .flatten()
        .filter(|e| e.file_name().to_string_lossy().ends_with(".tmp"))
        .collect();
    assert!(tmp_leftovers.is_empty());

    // Writer remains operational and original threads are intact after rollback.
    storage.create_thread(None, "After Rollback", ThreadMode::Act, None, None)?;
    let titles: Vec<String> = storage
        .list_threads(None)?
        .into_iter()
        .map(|t| t.title)
        .collect();
    assert!(titles.iter().any(|t| t == "Original Live State"));
    assert!(titles.iter().any(|t| t == "After Rollback"));
    storage.shutdown()?;
    Ok(())
}

#[test]
fn swap_and_rollback_failure_poisons_writer_and_fails_closed()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let db_path = dir.path().join("poison_shutdown.sqlite");
    let backup_path = dir.path().join("backup.sqlite3");
    let storage = StorageHandle::open(&db_path)?;
    storage.create_thread(None, "Before Poison", ThreadMode::Act, None, None)?;
    storage.backup_database(&backup_path)?;

    let staged = restore::stage_and_validate_backup_with_kv(&backup_path, &db_path, &[])?;
    let quiesce = storage.read_pool.quiesce();
    storage.read_pool.drain_idle();
    let target_path = db_path.clone();
    let swap_res = storage.write_conn_slot(move |writer_conn| {
        restore::swap_live_database_with_rename(
            writer_conn,
            &target_path,
            staged,
            |_, _, safety_path| {
                std::fs::remove_file(safety_path)?;
                Err(std::io::Error::other("injected rename failure"))
            },
        )
    });
    drop(quiesce);

    let Err(err) = swap_res else {
        return Err("double swap+rollback failure must return Err".into());
    };
    assert_eq!(err.key, DiagnosticKey::StorageIoError);
    assert_eq!(err.detail_code.as_deref(), Some("restore_rollback_copy"));

    // Subsequent synchronous writes, queued writes, and restores fail closed.
    let Err(write_err) = storage.set_kv_meta("after.poison".to_owned(), "1".to_owned()) else {
        return Err("write on poisoned handle must fail closed".into());
    };
    assert_eq!(write_err.key, DiagnosticKey::StorageIoError);
    let Err(queued_err) = storage.try_write_queued("poison_check", |_| Ok(())) else {
        return Err("try_write_queued on poisoned handle must fail closed".into());
    };
    assert_eq!(queued_err.key, DiagnosticKey::StorageIoError);
    let Err(restore_err) = storage.restore_database(&backup_path) else {
        return Err("restore on poisoned handle must fail closed".into());
    };
    assert_eq!(restore_err.key, DiagnosticKey::StorageIoError);

    // shutdown() exits cleanly without panicking when poisoned.
    let Err(shutdown_err) = storage.shutdown() else {
        return Err("shutdown on poisoned handle must report StorageIoError".into());
    };
    assert_eq!(shutdown_err.key, DiagnosticKey::StorageIoError);

    // Drop without shutdown() also exits cleanly when poisoned.
    let db_drop = dir.path().join("poison_drop.sqlite");
    let drop_storage = StorageHandle::open(&db_drop)?;
    let staged_drop = restore::stage_and_validate_backup_with_kv(&backup_path, &db_drop, &[])?;
    let quiesce_drop = drop_storage.read_pool.quiesce();
    drop_storage.read_pool.drain_idle();
    let drop_target = db_drop.clone();
    let drop_swap_res = drop_storage.write_conn_slot(move |writer_conn| {
        restore::swap_live_database_with_rename(
            writer_conn,
            &drop_target,
            staged_drop,
            |_, _, safety_path| {
                std::fs::remove_file(safety_path)?;
                Err(std::io::Error::other("injected rename failure"))
            },
        )
    });
    drop(quiesce_drop);
    assert!(drop_swap_res.is_err());
    drop(drop_storage);
    Ok(())
}

#[test]
fn older_schema_restore_leaves_zero_temp_leaks_and_forensic_delete_prunes_all_backups()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let db_path = dir.path().join("bistre.sqlite");
    let storage = StorageHandle::open(&db_path)?;
    let thread = storage.create_thread(None, "Secret Thread", ThreadMode::Act, None, None)?;
    storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "classified payload".to_owned(),
        None,
    )?;

    let older_backup = dir.path().join("older.sqlite3");
    storage.backup_database(&older_backup)?;
    let conn = Connection::open(&older_backup)?;
    conn.pragma_update(None, "user_version", CURRENT_SCHEMA_VERSION - 1)?;
    drop(conn);

    storage.restore_database(&older_backup)?;
    let leaked: Vec<String> = std::fs::read_dir(dir.path())?
        .flatten()
        .map(|e| e.file_name().to_string_lossy().into_owned())
        .filter(|name| {
            name.contains(".tmp.") && (name.contains(".pre-v") || name.ends_with(".migrate.lock"))
        })
        .collect();
    assert!(
        leaked.is_empty(),
        "older-schema restore must not leak temp backup/lock files: {leaked:?}"
    );

    // Seed synthetic legacy leaked backups alongside the real .pre-restore-*.bak created above,
    // plus non-matching .bak files that must be preserved.
    let pre_v = dir.path().join("bistre.sqlite.pre-v21.bak");
    let tmp_pre_v = dir.path().join(".tmp.123.pre-v21.bak");
    let sibling_tmp_pre_v = dir.path().join(".bistre.sqlite.123.tmp.pre-v21.bak");
    let keep_tmp_bak = dir.path().join(".tmp.unrelated.bak");
    let keep_sibling_bak = dir.path().join(".bistre.sqlite.unrelated.bak");
    bistre_protocol::atomic_write_bytes(&pre_v, b"stale-pre-v")?;
    bistre_protocol::atomic_write_bytes(&tmp_pre_v, b"stale-tmp-pre-v")?;
    bistre_protocol::atomic_write_bytes(&sibling_tmp_pre_v, b"stale-sibling-tmp-pre-v")?;
    bistre_protocol::atomic_write_bytes(&keep_tmp_bak, b"keep-tmp")?;
    bistre_protocol::atomic_write_bytes(&keep_sibling_bak, b"keep-sibling")?;

    storage.delete_thread(thread.id)?;
    storage.flush_forensic_scrub()?;

    let mut remaining_baks: Vec<String> = std::fs::read_dir(dir.path())?
        .flatten()
        .map(|e| e.file_name().to_string_lossy().into_owned())
        .filter(|name| {
            Path::new(name)
                .extension()
                .is_some_and(|ext| ext.eq_ignore_ascii_case("bak"))
        })
        .collect();
    remaining_baks.sort();
    assert_eq!(
        remaining_baks,
        vec![
            ".bistre.sqlite.unrelated.bak".to_owned(),
            ".tmp.unrelated.bak".to_owned(),
        ],
        "forensic delete must prune all .pre-v, .tmp.*.pre-v, and .pre-restore backups while preserving unrelated .bak files"
    );
    storage.shutdown()?;
    Ok(())
}

#[test]
fn restore_with_stale_fts_preserves_secure_delete_and_updates_handle()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let db_path = dir.path().join("bistre.sqlite");
    let storage = StorageHandle::open(&db_path)?;
    let thread = storage.create_thread(None, "FTS Restore", ThreadMode::Act, None, None)?;
    storage.append_node(
        thread.id,
        None,
        NodeRole::User,
        "searchable alpha token".to_owned(),
        None,
    )?;

    let stale_backup = dir.path().join("stale_fts.sqlite3");
    storage.backup_database(&stale_backup)?;
    {
        let conn = Connection::open(&stale_backup)?;
        conn.execute(
            "INSERT OR REPLACE INTO kv_meta (key, value) VALUES ('search.fts_stale', '1')",
            [],
        )?;
        conn.execute(
            "INSERT INTO nodes_fts(nodes_fts, rank) VALUES('secure-delete', 0)",
            [],
        )?;
    }

    storage
        .fts_repair
        .set_secure_delete_status(durability::FtsSecureDeleteStatus::from_bits(0));
    storage.restore_database(&stale_backup)?;

    assert!(
        storage.fts_repair.secure_delete_status().nodes_word,
        "StorageHandle.fts_repair secure-delete status must be updated after restore"
    );
    let conn = storage.open_reader()?;
    let sd: i64 = conn.query_row(
        "SELECT v FROM nodes_fts_config WHERE k = 'secure-delete'",
        [],
        |r| r.get(0),
    )?;
    assert_eq!(
        sd, 1,
        "nodes_fts must retain secure-delete = 1 after rebuilding stale index"
    );
    drop(conn);
    storage.shutdown()?;
    Ok(())
}

#[test]
fn backup_rejects_corrupted_temp_file_and_bounds_retries_under_contention()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let db_path = dir.path().join("bistre.sqlite");
    let storage = StorageHandle::open(&db_path)?;
    storage.create_thread(None, "Backup Target", ThreadMode::Act, None, None)?;

    // 1. Corrupted temp file must be rejected by quick_check before rename without touching dest.
    let dest = dir.path().join("dest.sqlite3");
    bistre_protocol::atomic_write_bytes(&dest, b"original-good-dest")?;
    let bad_tmp = dir.path().join(".dest.sqlite3.bad.tmp");
    bistre_protocol::atomic_write_bytes(&bad_tmp, &[0xFF_u8; 4096])?;
    let Err(corrupt_err) =
        backup::finalize_backup_temp_file(&bad_tmp, &dest, DiagnosticKey::ExportFailed)
    else {
        return Err("corrupted backup temp file must fail quick_check".into());
    };
    assert_eq!(
        classify_storage_error(&corrupt_err),
        StorageErrorKind::StorageCorrupt
    );
    assert_eq!(std::fs::read(&dest)?, b"original-good-dest");

    // 2. Zero wall-clock budget returns StorageBusy immediately instead of looping unboundedly.
    let reader = storage.open_reader()?;
    let busy_dest = dir.path().join("busy.sqlite3");
    let Err(busy_err) = backup::vacuum_into_atomic_with_budget(
        &reader,
        &busy_dest,
        DiagnosticKey::ExportFailed,
        0,
        std::time::Duration::ZERO,
    ) else {
        return Err("expired backup budget must return StorageBusy".into());
    };
    assert_eq!(busy_err.key, DiagnosticKey::StorageBusy);
    assert!(std::fs::symlink_metadata(&busy_dest).is_err());
    drop(reader);
    storage.shutdown()?;
    Ok(())
}

#[test]
fn backup_progress_and_stall_budget_enforce_exact_retry_bounds()
-> Result<(), Box<dyn std::error::Error>> {
    let mut retries = 0_u32;
    backup::record_backup_stall(&mut retries, 1)?;
    assert_eq!(retries, 1);
    let Err(err) = backup::record_backup_stall(&mut retries, 1) else {
        return Err("second stall must exceed max_busy_retries=1".into());
    };
    assert_eq!(err.key, DiagnosticKey::StorageBusy);

    let mut prev = None;
    let mut progress_retries = 0_u32;
    backup::check_backup_progress(&mut prev, 10, &mut progress_retries, 0)?;
    backup::check_backup_progress(&mut prev, 5, &mut progress_retries, 0)?;
    assert_eq!(progress_retries, 0);
    assert_eq!(prev, Some(5));

    let Err(eq_err) = backup::check_backup_progress(&mut prev, 5, &mut progress_retries, 0) else {
        return Err("unchanged remaining pages must count as a stall".into());
    };
    assert_eq!(eq_err.key, DiagnosticKey::StorageBusy);

    let mut reset_retries = 0_u32;
    let mut reset_prev = Some(5);
    let Err(gt_err) = backup::check_backup_progress(&mut reset_prev, 8, &mut reset_retries, 0)
    else {
        return Err("increased remaining pages must count as a stall".into());
    };
    assert_eq!(gt_err.key, DiagnosticKey::StorageBusy);
    Ok(())
}

#[test]
fn live_migration_prunes_older_pre_migration_backups_to_one()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let db_path = dir.path().join("bistre.sqlite");
    let storage = StorageHandle::open(&db_path)?;
    storage.shutdown()?;

    let conn = Connection::open(&db_path)?;
    conn.pragma_update(None, "user_version", CURRENT_SCHEMA_VERSION - 1)?;
    drop(conn);

    let old_v1 = dir.path().join("bistre.sqlite.pre-v1.bak");
    let old_v2 = dir.path().join("bistre.sqlite.pre-v2.bak");
    bistre_protocol::atomic_write_bytes(&old_v1, b"old-v1")?;
    bistre_protocol::atomic_write_bytes(&old_v2, b"old-v2")?;

    let reopened = StorageHandle::open(&db_path)?;
    reopened.shutdown()?;

    assert!(
        std::fs::symlink_metadata(&old_v1).is_err(),
        "live migration must prune older .pre-v1.bak"
    );
    assert!(
        std::fs::symlink_metadata(&old_v2).is_err(),
        "live migration must prune older .pre-v2.bak"
    );
    let latest = dir
        .path()
        .join(format!("bistre.sqlite.pre-v{CURRENT_SCHEMA_VERSION}.bak"));
    assert!(
        std::fs::symlink_metadata(&latest).is_ok(),
        "live migration must retain the latest pre-migration backup"
    );
    Ok(())
}

#[test]
fn stage_restore_reads_attachment_digests_from_backup() -> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let db_path = dir.path().join("bistre.sqlite");
    let storage = StorageHandle::open(&db_path)?;
    let thread = storage.create_thread(None, "Attachment Thread", ThreadMode::Act, None, None)?;
    super::seed_attachment_row(
        &storage,
        &thread.id,
        None,
        "deadbeef",
        "blobs/deadbeef.bin",
        "payload",
    )?;
    let backup_path = dir.path().join("with_attachment.sqlite3");
    storage.backup_database(&backup_path)?;

    let staged = storage.stage_restore_database(&backup_path, &[])?;
    assert_eq!(
        staged.attachment_digests(),
        &[("blobs/deadbeef.bin".to_owned(), "deadbeef".to_owned())]
    );
    storage.shutdown()?;
    Ok(())
}

#[test]
fn prune_numbered_backups_retains_latest_pre_restore_and_isolates_tags()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let db_path = dir.path().join("bistre.sqlite");
    let seed = [
        "bistre.sqlite.pre-restore-99.bak",
        "bistre.sqlite.pre-restore-100.bak",
        "bistre.sqlite.pre-restore-1000.bak",
        "bistre.sqlite.pre-restore-2000.bak",
        "bistre.sqlite.pre-restore-abc.bak",
        "bistre.sqlite.pre-restore--5.bak",
        "bistre.sqlite.pre-restore-.bak",
        "bistre.sqlite.pre-v15.bak",
        "other.sqlite.pre-restore-1.bak",
        "unrelated.bak",
    ];
    for name in seed {
        bistre_protocol::atomic_write_bytes(&dir.path().join(name), b"snap")?;
    }

    backup::prune_numbered_backups(&db_path, ".pre-restore-", 2);
    let exists = |name: &str| std::fs::symlink_metadata(dir.path().join(name)).is_ok();

    // Numeric descending order keeps 2000 and 1000 (not lexical "99").
    assert!(!exists("bistre.sqlite.pre-restore-99.bak"));
    assert!(!exists("bistre.sqlite.pre-restore-100.bak"));
    assert!(exists("bistre.sqlite.pre-restore-1000.bak"));
    assert!(exists("bistre.sqlite.pre-restore-2000.bak"));

    // Non-numeric, negative, empty, cross-tag, and other-DB files remain untouched.
    for kept in [
        "bistre.sqlite.pre-restore-abc.bak",
        "bistre.sqlite.pre-restore--5.bak",
        "bistre.sqlite.pre-restore-.bak",
        "bistre.sqlite.pre-v15.bak",
        "other.sqlite.pre-restore-1.bak",
        "unrelated.bak",
    ] {
        assert!(exists(kept), "must preserve {kept}");
    }

    // `keep_latest == 0` removes all remaining valid pre-restore backups only.
    backup::prune_numbered_backups(&db_path, ".pre-restore-", 0);
    assert!(!exists("bistre.sqlite.pre-restore-1000.bak"));
    assert!(!exists("bistre.sqlite.pre-restore-2000.bak"));
    assert!(exists("bistre.sqlite.pre-v15.bak"));
    assert!(exists("bistre.sqlite.pre-restore-abc.bak"));
    Ok(())
}
