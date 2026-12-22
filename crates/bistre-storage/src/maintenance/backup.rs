//! Crash-safe SQLite online backups (`rusqlite::backup::Backup`), advisory migration locking,
//! native non-UTF-8 path handling, and bounded backup/log retention (`D3-01`, `D3-04`, `A-049`, `A-121`, `A-171`).

use std::collections::HashSet;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, TempFileGuard, ensure_private_dir,
    restrict_file_permissions, sync_parent_dir, unique_sibling_tmp,
};
use rusqlite::{
    Connection, OpenFlags,
    backup::{Backup, StepResult},
};

use crate::durability::{
    STORAGE_DETAIL_CORRUPT, STORAGE_DETAIL_READONLY, StorageErrorKind, append_os_suffix,
    classify_storage_error, map_sqlite_err, open_readonly_connection,
};

/// Maximum orphaned `task_logs/` files removed in a single bounded maintenance pass (`D3-04`).
const MAX_PRUNED_TASK_LOGS_PER_PASS: usize = 2_000;

/// Acquires an advisory exclusive file lock `<db_path>.migrate.lock` to serialize pre-migration
/// backup and migration execution across processes (`D3-01`).
pub(crate) fn acquire_migration_lock(db_path: &Path) -> BistreResult<std::fs::File> {
    let lock_path = append_os_suffix(db_path, ".migrate.lock");
    let file = std::fs::OpenOptions::new()
        .create(true)
        .read(true)
        .write(true)
        .truncate(false)
        .open(&lock_path)
        .map_err(|_| {
            BistreError::with_detail(DiagnosticKey::StorageIoError, "migrate_lock_open")
        })?;
    if let Err(err) = restrict_file_permissions(&lock_path) {
        tracing::debug!(error = %err, "migration lock permission hardening skipped");
    }
    file.lock()
        .map_err(|_| BistreError::with_detail(DiagnosticKey::StorageBusy, "migrate_lock"))?;
    Ok(file)
}

/// Pages copied per online backup step before briefly yielding lock pressure.
const BACKUP_PAGES_PER_STEP: i32 = 256;
/// Brief pause between backup steps when concurrent writers contend on the source WAL.
const BACKUP_STEP_PAUSE: Duration = Duration::from_millis(5);
/// Maximum contention/non-progress retries permitted during one online backup.
pub(crate) const MAX_BACKUP_BUSY_RETRIES: u32 = 200;
/// Maximum wall-clock duration permitted for one online backup before returning `StorageBusy`.
pub(crate) const MAX_BACKUP_WALL_TIME: Duration = Duration::from_secs(30);

/// Writes an atomic, WAL-consistent SQLite backup snapshot outside any transaction using
/// SQLite's online `rusqlite::backup::Backup` API. Natively supports non-UTF-8 destination paths
/// (`A-171`), enforces `0o600` permissions (`A-049`), runs `PRAGMA quick_check` before rename,
/// fsyncs the destination directory, and unlinks partial outputs on failure including
/// `SQLITE_FULL` / `ENOSPC` (`D3-04`).
pub(crate) fn vacuum_into_atomic(
    conn: &Connection,
    dest: &Path,
    err_key: DiagnosticKey,
) -> BistreResult<()> {
    vacuum_into_atomic_with_budget(
        conn,
        dest,
        err_key,
        MAX_BACKUP_BUSY_RETRIES,
        MAX_BACKUP_WALL_TIME,
    )
}

pub(crate) fn vacuum_into_atomic_with_budget(
    conn: &Connection,
    dest: &Path,
    err_key: DiagnosticKey,
    max_busy_retries: u32,
    max_duration: Duration,
) -> BistreResult<()> {
    if let Some(parent) = dest.parent()
        && !parent.as_os_str().is_empty()
    {
        ensure_private_dir(parent).map_err(|err| map_io_backup_err(&err, err_key, "backup_dir"))?;
    }
    let tmp = unique_sibling_tmp(dest);
    let mut tmp_guard = TempFileGuard::new(tmp.clone());

    if let Err(err) =
        run_online_backup_with_budget(conn, &tmp, err_key, max_busy_retries, max_duration)
    {
        remove_sqlite_sidecars(&tmp);
        return Err(err);
    }

    finalize_backup_temp_file(&tmp, dest, err_key)?;
    tmp_guard.disarm();
    Ok(())
}

/// Verifies `PRAGMA quick_check`, enforces `0o600`, `sync_all`, atomic rename, and parent-dir
/// `fsync` on a staged backup file.
pub(crate) fn finalize_backup_temp_file(
    tmp: &Path,
    dest: &Path,
    err_key: DiagnosticKey,
) -> BistreResult<()> {
    if let Err(err) = verify_backup_quick_check(tmp) {
        remove_sqlite_sidecars(tmp);
        return Err(err);
    }
    restrict_file_permissions(tmp)
        .map_err(|err| map_io_backup_err(&err, err_key, "backup_perms"))?;
    std::fs::OpenOptions::new()
        .write(true)
        .open(tmp)
        .and_then(|f| f.sync_all())
        .map_err(|err| map_io_backup_err(&err, err_key, "backup_sync"))?;
    std::fs::rename(tmp, dest).map_err(|err| map_io_backup_err(&err, err_key, "backup_rename"))?;
    sync_parent_dir(dest).map_err(|err| map_io_backup_err(&err, err_key, "backup_dir_sync"))?;
    Ok(())
}

fn verify_backup_quick_check(tmp_path: &Path) -> BistreResult<()> {
    let ro = open_readonly_connection(tmp_path)?;
    let status: String = ro
        .pragma_query_value(None, "quick_check", |r| r.get(0))
        .map_err(map_sqlite_err)?;
    if !status.eq_ignore_ascii_case("ok") {
        return Err(BistreError::with_detail(
            DiagnosticKey::StorageIoError,
            format!("{STORAGE_DETAIL_CORRUPT}_quick_check"),
        ));
    }
    Ok(())
}

pub(crate) fn record_backup_stall(
    busy_retries: &mut u32,
    max_busy_retries: u32,
) -> BistreResult<()> {
    *busy_retries = busy_retries.saturating_add(1);
    if *busy_retries > max_busy_retries {
        return Err(BistreError::with_detail(
            DiagnosticKey::StorageBusy,
            "backup_busy",
        ));
    }
    Ok(())
}

pub(crate) fn check_backup_progress(
    prev_remaining: &mut Option<i32>,
    remaining: i32,
    busy_retries: &mut u32,
    max_busy_retries: u32,
) -> BistreResult<()> {
    if prev_remaining.is_some_and(|prev| remaining >= prev) {
        record_backup_stall(busy_retries, max_busy_retries)?;
    }
    *prev_remaining = Some(remaining);
    Ok(())
}

fn run_online_backup_with_budget(
    src_conn: &Connection,
    tmp_path: &Path,
    err_key: DiagnosticKey,
    max_busy_retries: u32,
    max_duration: Duration,
) -> BistreResult<()> {
    let flags = OpenFlags::SQLITE_OPEN_READ_WRITE
        | OpenFlags::SQLITE_OPEN_CREATE
        | OpenFlags::SQLITE_OPEN_NO_MUTEX;
    let mut dst_conn = Connection::open_with_flags(tmp_path, flags)
        .map_err(|err| map_backup_sqlite_err(err, err_key, "backup_open"))?;
    // Tighten destination permissions before copying pages so backup contents are never world-readable.
    restrict_file_permissions(tmp_path)
        .map_err(|err| map_io_backup_err(&err, err_key, "backup_perms"))?;
    let backup = Backup::new(src_conn, &mut dst_conn)
        .map_err(|err| map_backup_sqlite_err(err, err_key, "backup_init"))?;
    let start = Instant::now();
    let mut busy_retries = 0_u32;
    let mut prev_remaining: Option<i32> = None;
    loop {
        if start.elapsed() >= max_duration {
            return Err(BistreError::with_detail(
                DiagnosticKey::StorageBusy,
                "backup_timeout",
            ));
        }
        match backup.step(BACKUP_PAGES_PER_STEP) {
            Ok(StepResult::Done) => break,
            Ok(_) => {
                check_backup_progress(
                    &mut prev_remaining,
                    backup.progress().remaining,
                    &mut busy_retries,
                    max_busy_retries,
                )?;
                std::thread::park_timeout(BACKUP_STEP_PAUSE);
            }
            Err(rusqlite::Error::SqliteFailure(ffi_err, _))
                if matches!(
                    ffi_err.code,
                    rusqlite::ErrorCode::DatabaseBusy | rusqlite::ErrorCode::DatabaseLocked
                ) =>
            {
                record_backup_stall(&mut busy_retries, max_busy_retries)?;
                std::thread::park_timeout(BACKUP_STEP_PAUSE);
            }
            Err(err) => return Err(map_backup_sqlite_err(err, err_key, "backup_step")),
        }
    }
    drop(backup);
    drop(dst_conn);
    Ok(())
}

fn map_backup_sqlite_err(
    err: rusqlite::Error,
    err_key: DiagnosticKey,
    detail: &str,
) -> BistreError {
    tracing::error!(error = %err, stage = detail, "SQLite online backup failed");
    let mapped = map_sqlite_err(err);
    match classify_storage_error(&mapped) {
        StorageErrorKind::StorageDiskFull
        | StorageErrorKind::StorageReadOnly
        | StorageErrorKind::StorageCorrupt => mapped,
        _ if err_key == DiagnosticKey::ExportFailed => mapped,
        _ => BistreError::with_detail(err_key, detail),
    }
}

fn remove_file_if_exists(path: &Path, context: &str) -> bool {
    match std::fs::remove_file(path) {
        Ok(()) => true,
        Err(err) => {
            if let std::io::ErrorKind::NotFound = err.kind() {
                return false;
            }
            tracing::debug!(error = %err, context, "file removal skipped");
            false
        }
    }
}

pub(crate) fn remove_sqlite_sidecars(path: &Path) {
    for suffix in ["-journal", "-wal", "-shm"] {
        remove_file_if_exists(&append_os_suffix(path, suffix), "sqlite_sidecar");
    }
}

fn map_io_backup_err(
    err: &std::io::Error,
    fallback_key: DiagnosticKey,
    detail: &str,
) -> BistreError {
    if err.kind() == std::io::ErrorKind::StorageFull || matches!(err.raw_os_error(), Some(28 | 112))
    {
        return BistreError::with_detail(DiagnosticKey::StorageDiskFull, detail);
    }
    if err.kind() == std::io::ErrorKind::PermissionDenied
        || err.kind() == std::io::ErrorKind::ReadOnlyFilesystem
    {
        return BistreError::with_detail(DiagnosticKey::StorageIoError, STORAGE_DETAIL_READONLY);
    }
    BistreError::with_detail(fallback_key, detail)
}

/// Creates a pre-migration `.pre-v{from+1}.bak` snapshot strictly outside any SQLite transaction.
/// Skips `from == 0` (fresh DB). Unlinks partial backups on failure and preserves typed errors.
pub(crate) fn backup_before_migration_unlocked(
    conn: &Connection,
    db_path: &Path,
    from: u32,
) -> BistreResult<()> {
    if from == 0 || std::fs::symlink_metadata(db_path).is_err() {
        return Ok(());
    }
    let backup_path = append_os_suffix(db_path, &format!(".pre-v{}.bak", from + 1));
    if std::fs::symlink_metadata(&backup_path).is_ok() {
        return Ok(());
    }
    if let Err(err) = vacuum_into_atomic(conn, &backup_path, DiagnosticKey::StorageMigrationFailed)
    {
        remove_file_if_exists(&backup_path, "partial_pre_migration_backup");
        return Err(match classify_storage_error(&err) {
            StorageErrorKind::StorageDiskFull
            | StorageErrorKind::StorageReadOnly
            | StorageErrorKind::StorageCorrupt => err,
            _ => BistreError::with_detail(
                DiagnosticKey::StorageMigrationFailed,
                format!("backup_v{from}"),
            ),
        });
    }
    Ok(())
}

/// Removes sibling `<db_name>.pre-v*.bak` backups beyond `keep_latest` (`D3-04`, `A-121`).
pub(crate) fn prune_pre_migration_backups(db_path: &Path, keep_latest: usize) {
    prune_numbered_backups(db_path, ".pre-v", keep_latest);
}

/// Removes all retained pre-migration (`.pre-v*.bak`), pre-restore (`.pre-restore-*.bak`),
/// and orphaned temp-migration (`.tmp.*.pre-v*.bak` / `.<db_name>.*.tmp.pre-v*.bak`) plaintext
/// database copies during forensic deletion.
pub(crate) fn prune_all_forensic_backups(db_path: &Path) {
    prune_pre_migration_backups(db_path, 0);
    prune_numbered_backups(db_path, ".pre-restore-", 0);
    let Some(parent) = db_path.parent() else {
        return;
    };
    let Some(db_name) = db_path.file_name().and_then(|n| n.to_str()) else {
        return;
    };
    let sibling_tmp_prefix = format!(".{db_name}.");
    let Ok(entries) = std::fs::read_dir(parent) else {
        return;
    };
    for entry in entries.flatten() {
        let name = entry.file_name();
        let Some(name_str) = name.to_str() else {
            continue;
        };
        let is_leaked_tmp_bak = Path::new(name_str)
            .extension()
            .is_some_and(|ext| ext.eq_ignore_ascii_case("bak"))
            && ((name_str.starts_with(".tmp.") && name_str.contains(".pre-v"))
                || (name_str.starts_with(&sibling_tmp_prefix) && name_str.contains(".tmp.pre-v")));
        if is_leaked_tmp_bak {
            remove_file_if_exists(&entry.path(), "forensic_leaked_backup");
        }
    }
}

/// Removes sibling `<db_name><infix><number>.bak` backups beyond `keep_latest`.
pub(crate) fn prune_numbered_backups(db_path: &Path, infix: &str, keep_latest: usize) {
    let Some(parent) = db_path.parent() else {
        return;
    };
    let Some(db_name) = db_path.file_name().and_then(|n| n.to_str()) else {
        return;
    };
    let prefix = format!("{db_name}{infix}");
    let Ok(entries) = std::fs::read_dir(parent) else {
        return;
    };
    let mut backups: Vec<(u64, PathBuf)> = Vec::new();
    for entry in entries.flatten() {
        let name = entry.file_name();
        let Some(name_str) = name.to_str() else {
            continue;
        };
        if let Some(id_str) = name_str
            .strip_prefix(&prefix)
            .and_then(|rest| rest.strip_suffix(".bak"))
            && let Ok(id) = id_str.parse::<u64>()
        {
            backups.push((id, entry.path()));
        }
    }
    backups.sort_by_key(|a| std::cmp::Reverse(a.0));
    for (_, path) in backups.into_iter().skip(keep_latest) {
        remove_file_if_exists(&path, "retained_backup");
    }
}

/// Best-effort cleanup of orphaned `<data_dir>/task_logs/` files not referenced by any known task (`D3-04`).
pub(crate) fn cleanup_orphaned_logs(conn: &Connection, db_path: &Path) {
    let Some(data_dir) = db_path.parent() else {
        return;
    };
    let mut known = HashSet::new();
    if let Ok(mut stmt) = conn.prepare("SELECT id FROM background_tasks")
        && let Ok(rows) = stmt.query_map([], |row| row.get::<_, String>(0))
    {
        for id in rows.flatten() {
            known.insert(id);
        }
    }
    let log_dir = data_dir.join("task_logs");
    let Ok(entries) = std::fs::read_dir(&log_dir) else {
        return;
    };
    let mut removed = 0_usize;
    for entry in entries.flatten().take(MAX_PRUNED_TASK_LOGS_PER_PASS) {
        let path = entry.path();
        if entry
            .file_type()
            .is_ok_and(|t| t.is_dir() || t.is_symlink())
        {
            continue;
        }
        let stem = path
            .file_stem()
            .and_then(|s| s.to_str())
            .unwrap_or_default();
        if !known.contains(stem) && remove_file_if_exists(&path, "orphaned_task_log") {
            removed = removed.saturating_add(1);
        }
    }
    if removed > 0 {
        tracing::info!(removed, "pruned orphaned task_logs files");
    }
}
