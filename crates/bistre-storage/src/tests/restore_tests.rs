//! Unit and integration tests for validated SQLite database restore.

use std::sync::mpsc;

use super::super::*;

#[test]
fn restore_db_replaces_data_writes_snapshot() -> Result<(), Box<dyn std::error::Error>> {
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
fn restore_rejects_corrupt_future_schema() -> Result<(), Box<dyn std::error::Error>> {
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
fn restore_validates_dir_format_size_bounds() -> Result<(), Box<dyn std::error::Error>> {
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
fn swap_rename_failure_rolls_back_writer() -> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let db_path = dir.path().join("bistre.sqlite");
    let backup_path = dir.path().join("backup.sqlite3");
    let storage = StorageHandle::open(&db_path)?;
    storage.create_thread(None, "Backup State", ThreadMode::Act, None, None)?;
    storage.backup_database(&backup_path)?;
    storage.create_thread(None, "Original Live State", ThreadMode::Act, None, None)?;

    let staged = restore::stage_backup_with_kv(&backup_path, &db_path, &[])?;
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
fn swap_rollback_failure_poisons_writer() -> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let db_path = dir.path().join("poison_shutdown.sqlite");
    let backup_path = dir.path().join("backup.sqlite3");
    let storage = StorageHandle::open(&db_path)?;
    storage.create_thread(None, "Before Poison", ThreadMode::Act, None, None)?;
    storage.backup_database(&backup_path)?;

    let staged = restore::stage_backup_with_kv(&backup_path, &db_path, &[])?;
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
    let staged_drop = restore::stage_backup_with_kv(&backup_path, &db_drop, &[])?;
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
fn restore_stale_fts_preserves_secure_delete() -> Result<(), Box<dyn std::error::Error>> {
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
            "INSERT INTO nodes_fts(nodes_fts, rank) VALUES('pgsz', 512)",
            [],
        )?;
    }

    storage.restore_database(&stale_backup)?;

    let conn = storage.open_reader()?;
    let pgsz: i64 = conn.query_row("SELECT v FROM nodes_fts_config WHERE k = 'pgsz'", [], |r| {
        r.get(0)
    })?;
    assert_eq!(
        pgsz, 4096,
        "nodes_fts must retain pgsz = 4096 after rebuilding stale index"
    );
    let mem_sd: i64 = conn.query_row(
        "SELECT v FROM memory_entries_fts_config WHERE k = 'secure-delete'",
        [],
        |r| r.get(0),
    )?;
    assert_eq!(
        mem_sd, 1,
        "memory_entries_fts must retain secure-delete = 1 after rebuilding stale index"
    );
    let mem_cjk_sd: i64 = conn.query_row(
        "SELECT v FROM memory_entries_fts_cjk_config WHERE k = 'secure-delete'",
        [],
        |r| r.get(0),
    )?;
    assert_eq!(
        mem_cjk_sd, 1,
        "memory_entries_fts_cjk must retain secure-delete = 1 after rebuilding stale index"
    );
    drop(conn);
    storage.shutdown()?;
    Ok(())
}

#[test]
fn backup_rejects_corrupt_temp_file() -> Result<(), Box<dyn std::error::Error>> {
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
    assert_eq!(
        bistre_protocol::read_bounded_bytes(&dest, 16 * 1024 * 1024)?,
        b"original-good-dest"
    );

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
fn backup_stall_budget_enforces_retry_bounds() -> Result<(), Box<dyn std::error::Error>> {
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
fn stage_restore_reads_attachment_digests() -> Result<(), Box<dyn std::error::Error>> {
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
fn prune_numbered_backups_isolates_tags() -> Result<(), Box<dyn std::error::Error>> {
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

#[test]
fn failed_stage_backup_leaves_no_temp_or_sqlite_sidecar_files()
-> Result<(), Box<dyn std::error::Error>> {
    let src_dir = tempfile::tempdir()?;
    let stage_dir = tempfile::tempdir()?;
    let live_db = src_dir.path().join("live.sqlite");
    let storage = StorageHandle::open(&live_db)?;
    storage.create_thread(None, "Seed", ThreadMode::Act, None, None)?;

    // 1. Future schema downgrade (fails after `open_configured_writer` enables WAL mode).
    let future_backup = src_dir.path().join("future.sqlite3");
    storage.backup_database(&future_backup)?;
    let future_conn = Connection::open(&future_backup)?;
    future_conn.pragma_update(None, "user_version", CURRENT_SCHEMA_VERSION + 5)?;
    drop(future_conn);

    // 2. Missing required Bistre tables with `user_version == 1`.
    let missing_tables = src_dir.path().join("missing_tables.sqlite3");
    let missing_conn = Connection::open(&missing_tables)?;
    missing_conn.pragma_update(None, "user_version", 1_u32)?;
    missing_conn.execute_batch("CREATE TABLE unrelated (id INTEGER PRIMARY KEY);")?;
    drop(missing_conn);

    // 3. Integrity check failure on a corrupted payload page.
    let corrupt_backup = src_dir.path().join("corrupt.sqlite3");
    storage.backup_database(&corrupt_backup)?;
    let mut bytes = bistre_protocol::read_bounded_bytes(&corrupt_backup, 16 * 1024 * 1024)?;
    for byte in bytes.iter_mut().skip(4096).take(256) {
        *byte ^= 0xFF;
    }
    bistre_protocol::atomic_write_bytes(&corrupt_backup, &bytes)?;

    let target_db = stage_dir.path().join("bistre.sqlite");
    for candidate in [&future_backup, &missing_tables, &corrupt_backup] {
        let res = restore::stage_backup_with_kv(candidate, &target_db, &[]);
        assert!(res.is_err(), "candidate {candidate:?} must fail staging");
        let leftovers: Vec<String> = std::fs::read_dir(stage_dir.path())?
            .flatten()
            .map(|e| e.file_name().to_string_lossy().into_owned())
            .collect();
        assert!(
            leftovers.is_empty(),
            "failed stage_backup_with_kv for {candidate:?} leaked files: {leftovers:?}"
        );
    }

    storage.shutdown()?;
    Ok(())
}

fn wait_for_enqueued<T>(storage: &StorageHandle, target: u64, handle: &std::thread::JoinHandle<T>) {
    while storage.shared.enqueued_writes.load(Ordering::Acquire) < target && !handle.is_finished() {
        std::thread::yield_now();
    }
}

#[test]
fn queued_post_restore_writes_preserve_cursor_ring_fts_flags()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let db_path = dir.path().join("bistre.sqlite");
    let backup_path = dir.path().join("backup.sqlite3");
    let storage = StorageHandle::open_test_ephemeral(&db_path)?;

    let t1 = storage.create_thread(None, "Seed", ThreadMode::Act, None, None)?;
    let seed_cursor = storage.append_engine_event_log(
        Some(t1.id.clone()),
        &bistre_protocol::EngineEvent::DraftSaved {
            thread_id: t1.id.clone(),
            updated_at_ms: 1,
        },
    )?;
    storage.backup_database(&backup_path)?;

    // Diverge live DB: advance cursor and mark FTS stale.
    for ms in 2..=5 {
        storage.append_engine_event_log(
            Some(t1.id.clone()),
            &bistre_protocol::EngineEvent::DraftSaved {
                thread_id: t1.id.clone(),
                updated_at_ms: ms,
            },
        )?;
    }
    storage.set_kv_meta("search.fts_stale".to_owned(), "1".to_owned())?;
    assert!(storage.shared.fts_stale.load(Ordering::Acquire));
    assert!(!storage.shared.fts_active());

    let staged = storage.stage_restore_database(&backup_path, &[])?;

    // Hold the writer actor briefly so restore and a post-restore turn commit queue in FIFO order.
    let base_enqueued = storage.shared.enqueued_writes.load(Ordering::Acquire);
    let (entered_tx, entered_rx) = mpsc::sync_channel::<()>(1);
    let (release_tx, release_rx) = mpsc::sync_channel::<()>(1);
    let holder_storage = Arc::clone(&storage);
    let holder = std::thread::spawn(move || {
        holder_storage.write(move |_| {
            entered_tx
                .send(())
                .map_err(|_| BistreError::new(DiagnosticKey::InternalError))?;
            release_rx
                .recv()
                .map_err(|_| BistreError::new(DiagnosticKey::InternalError))?;
            Ok(())
        })
    });
    entered_rx.recv()?;
    // Wait for holder's own post-send counter increment so it cannot be mistaken for restore_thread.
    wait_for_enqueued(&storage, base_enqueued + 1, &holder);

    let restore_storage = Arc::clone(&storage);
    let restore_thread = std::thread::spawn(move || restore_storage.commit_staged_restore(staged));

    // Wait until commit_staged_restore has actually enqueued onto the writer actor FIFO queue.
    wait_for_enqueued(&storage, base_enqueued + 2, &restore_thread);
    let post_storage = Arc::clone(&storage);
    let post_tid = t1.id.clone();
    let post_thread = std::thread::spawn(move || {
        post_storage.commit_assistant_turn_atomic(AtomicAssistantCommit {
            thread_id: post_tid,
            parent_id: None,
            source_node_id: None,
            run_id: "run-post-restore".to_owned(),
            content: "post-restore reply".to_owned(),
            provider_meta_json: None,
            created_at_ms: 99,
            finalization: AtomicTurnFinalization {
                run_completion: None,
                wallet_settlement: None,
                log_events: true,
            },
        })
    });
    // Wait until post_thread has enqueued behind commit_staged_restore before releasing holder.
    wait_for_enqueued(&storage, base_enqueued + 3, &post_thread);

    release_tx.send(())?;
    holder.join().map_err(|_| "holder panicked")??;
    restore_thread.join().map_err(|_| "restore panicked")??;
    let committed = post_thread.join().map_err(|_| "post write panicked")??;
    assert_eq!(committed.node.content, "post-restore reply");

    let cur = storage.latest_event_cursor()?;
    assert_eq!(cur.epoch, 1);
    assert!(
        cur.cursor > seed_cursor,
        "post-restore event cursor {} must exceed seed cursor {}",
        cur.cursor,
        seed_cursor
    );
    let ring_events = storage
        .try_replay_live_events_from_ring(seed_cursor, 10)
        .ok_or("expected post-restore event in live ring")?;
    assert_eq!(ring_events.len(), 1);
    assert_eq!(ring_events.first().map(|e| e.cursor), Some(cur.cursor));
    assert!(!storage.shared.fts_stale.load(Ordering::Acquire));
    assert!(storage.shared.fts_active());
    Ok(())
}

#[test]
fn concurrent_latest_event_cursor_never_observes_torn_epoch_pair()
-> Result<(), Box<dyn std::error::Error>> {
    const HIGH_CURSOR: u64 = 100;
    const LOW_CURSOR: u64 = 5;
    let dir = tempfile::tempdir()?;
    let db_path = dir.path().join("seqlock.sqlite");
    let low_backup = dir.path().join("low.sqlite3");
    let high_backup = dir.path().join("high.sqlite3");

    let storage = StorageHandle::open_test_ephemeral(&db_path)?;
    storage.write(|conn| {
        conn.execute(
            "INSERT INTO engine_events_log (cursor, thread_id, event_json, created_at_ms) VALUES (?1, NULL, '{\"kind\":\"draft_saved\",\"thread_id\":\"t\",\"updated_at_ms\":1}', 1)",
            [i64::try_from(LOW_CURSOR).unwrap_or(5)],
        )
        .map_err(map_sqlite_err)?;
        Ok(())
    })?;
    storage.backup_database(&low_backup)?;

    storage.write(|conn| {
        conn.execute(
            "INSERT INTO engine_events_log (cursor, thread_id, event_json, created_at_ms) VALUES (?1, NULL, '{\"kind\":\"draft_saved\",\"thread_id\":\"t\",\"updated_at_ms\":2}', 2)",
            [i64::try_from(HIGH_CURSOR).unwrap_or(100)],
        )
        .map_err(map_sqlite_err)?;
        Ok(())
    })?;
    storage.backup_database(&high_backup)?;
    storage
        .shared
        .latest_cursor
        .store(HIGH_CURSOR, Ordering::Release);

    let done = Arc::new(AtomicBool::new(false));
    let torn = Arc::new(AtomicU64::new(0));
    let mut readers = Vec::new();
    for _ in 0..4 {
        let s = Arc::clone(&storage);
        let d = Arc::clone(&done);
        let t = Arc::clone(&torn);
        readers.push(std::thread::spawn(move || {
            while !d.load(Ordering::Acquire) {
                if let Ok(c) = s.latest_event_cursor() {
                    let expected = if c.epoch % 2 == 0 {
                        HIGH_CURSOR
                    } else {
                        LOW_CURSOR
                    };
                    if c.cursor != expected {
                        t.fetch_add(1, Ordering::Relaxed);
                    }
                }
            }
        }));
    }

    for i in 1..=20_u64 {
        let src = if i % 2 == 1 {
            &low_backup
        } else {
            &high_backup
        };
        let staged = storage.stage_restore_database(src, &[])?;
        storage.commit_staged_restore(staged)?;
    }
    done.store(true, Ordering::Release);
    for handle in readers {
        handle.join().map_err(|_| "reader panicked")?;
    }

    assert_eq!(
        torn.load(Ordering::Acquire),
        0,
        "readers must never observe a torn (storage_epoch, latest_cursor) pair"
    );
    let final_cur = storage.latest_event_cursor()?;
    assert_eq!(final_cur.epoch, 20);
    assert_eq!(final_cur.cursor, HIGH_CURSOR);
    Ok(())
}

fn copy_and_mutate_backup(
    src: &Path,
    dst: &Path,
    sql: &str,
) -> Result<(), Box<dyn std::error::Error>> {
    std::fs::copy(src, dst)?;
    let conn = Connection::open(dst)?;
    conn.execute_batch(sql)?;
    Ok(())
}

#[test]
fn restore_rejects_injected_triggers_views_tampered_ddl_and_extra_vtables()
-> Result<(), Box<dyn std::error::Error>> {
    let src_dir = tempfile::tempdir()?;
    let stage_dir = tempfile::tempdir()?;
    let db_path = src_dir.path().join("live.sqlite");
    let storage = StorageHandle::open(&db_path)?;
    let thread = storage.create_thread(None, "Clean Seed", ThreadMode::Act, None, None)?;
    storage.append_node(thread.id, None, NodeRole::User, "hello".to_owned(), None)?;
    let base_backup = src_dir.path().join("base.sqlite3");
    storage.backup_database(&base_backup)?;

    let cases = [
        (
            "extra_trigger.sqlite3",
            "CREATE TRIGGER evil_kv AFTER INSERT ON kv_meta BEGIN INSERT INTO kv_meta(key, value) VALUES('pwned', '1'); END;",
            "restore_schema_unexpected_object",
        ),
        (
            "extra_view.sqlite3",
            "CREATE VIEW evil_view AS SELECT id FROM threads;",
            "restore_schema_unexpected_view",
        ),
        (
            "tampered_nodes_ai.sqlite3",
            "DROP TRIGGER nodes_ai; CREATE TRIGGER nodes_ai AFTER INSERT ON nodes BEGIN INSERT INTO kv_meta(key, value) VALUES('tampered', '1'); END;",
            "restore_schema_definition_mismatch",
        ),
        (
            "extra_vtab.sqlite3",
            "CREATE VIRTUAL TABLE evil_fts USING fts5(body);",
            "restore_schema_unexpected_object",
        ),
    ];

    let target_db = stage_dir.path().join("bistre.sqlite");
    for (filename, sql, expected_detail) in cases {
        let crafted = src_dir.path().join(filename);
        copy_and_mutate_backup(&base_backup, &crafted, sql)?;
        let Err(err) = restore::stage_backup_with_kv(&crafted, &target_db, &[("override", "1")])
        else {
            return Err(format!("{filename} must be rejected by schema audit").into());
        };
        assert_eq!(err.key, DiagnosticKey::InvalidInput);
        assert_eq!(err.detail_code.as_deref(), Some(expected_detail));
        let leftovers: Vec<String> = std::fs::read_dir(stage_dir.path())?
            .flatten()
            .map(|e| e.file_name().to_string_lossy().into_owned())
            .collect();
        assert!(
            leftovers.is_empty(),
            "rejected {filename} leaked temp files: {leftovers:?}"
        );
    }

    storage.shutdown()?;
    Ok(())
}

#[test]
fn restore_rejects_symlink_and_allows_stat1_and_missing_fts_triggers()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let db_path = dir.path().join("bistre.sqlite");
    let storage = StorageHandle::open(&db_path)?;
    let thread = storage.create_thread(None, "Valid Backup", ThreadMode::Act, None, None)?;
    storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "preserved payload".to_owned(),
        None,
    )?;
    let backup_path = dir.path().join("valid.sqlite3");
    storage.backup_database(&backup_path)?;

    #[cfg(unix)]
    {
        let link_path = dir.path().join("symlink_backup.sqlite3");
        std::os::unix::fs::symlink(&backup_path, &link_path)?;
        let Err(sym_err) = storage.restore_database(&link_path) else {
            return Err("symlink backup source must be rejected".into());
        };
        assert_eq!(sym_err.key, DiagnosticKey::InvalidInput);
        assert_eq!(
            sym_err.detail_code.as_deref(),
            Some("restore_source_not_regular_file")
        );
    }

    // Valid backup with `sqlite_stat1` (from ANALYZE / PRAGMA optimize) and dropped optional FTS5
    // sync triggers must still pass canonical schema audit and restore cleanly.
    let stat_and_fallback_backup = dir.path().join("stat1_no_triggers.sqlite3");
    copy_and_mutate_backup(
        &backup_path,
        &stat_and_fallback_backup,
        &format!("ANALYZE; {}", schema::DROP_SEARCH_TRIGGERS_SQL),
    )?;
    let staged = storage
        .stage_restore_database(&stat_and_fallback_backup, &[("restore.override.key", "ok")])?;
    let report = storage.commit_staged_restore(staged)?;
    assert_eq!(report.thread_count, 1);
    assert_eq!(
        storage.get_kv_meta("restore.override.key")?.as_deref(),
        Some("ok")
    );
    assert_eq!(storage.list_nodes(&thread.id)?.len(), 1);
    storage.shutdown()?;
    Ok(())
}
