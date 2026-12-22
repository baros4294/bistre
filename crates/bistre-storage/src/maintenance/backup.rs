//! Crash-safe SQLite online backups (`rusqlite::backup::Backup`), advisory migration locking,
//! native non-UTF-8 path handling, and bounded backup/log retention (`D3-01`, `D3-04`, `A-049`, `A-121`, `A-171`).

use std::collections::HashSet;
use std::path::{Path, PathBuf};
use std::time::Duration;

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, TempFileGuard, ensure_private_dir,
    rename_with_sharing_retry_sync, restrict_file_permissions, unique_sibling_tmp,
};
use rusqlite::{Connection, OpenFlags, backup::Backup};

use crate::durability::{
    STORAGE_DETAIL_READONLY, StorageErrorKind, append_os_suffix, classify_storage_error,
    map_sqlite_err,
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

/// Writes an atomic, WAL-consistent SQLite backup snapshot outside any transaction using
/// SQLite's online `rusqlite::backup::Backup` API. Natively supports non-UTF-8 destination paths
/// (`A-171`), enforces `0o600` permissions (`A-049`), and unlinks partial outputs on failure
/// including `SQLITE_FULL` / `ENOSPC` (`D3-04`).
pub(crate) fn vacuum_into_atomic(
    conn: &Connection,
    dest: &Path,
    err_key: DiagnosticKey,
) -> BistreResult<()> {
    if let Some(parent) = dest.parent()
        && !parent.as_os_str().is_empty()
    {
        ensure_private_dir(parent).map_err(|err| map_io_backup_err(&err, err_key, "backup_dir"))?;
    }
    let tmp = unique_sibling_tmp(dest);
    let mut tmp_guard = TempFileGuard::new(tmp.clone());

    if let Err(err) = run_online_backup(conn, &tmp, err_key) {
        cleanup_backup_sidecars(&tmp);
        return Err(err);
    }

    restrict_file_permissions(&tmp)
        .map_err(|err| map_io_backup_err(&err, err_key, "backup_perms"))?;
    std::fs::OpenOptions::new()
        .write(true)
        .open(&tmp)
        .and_then(|f| f.sync_all())
        .map_err(|err| map_io_backup_err(&err, err_key, "backup_sync"))?;
    rename_with_sharing_retry_sync(&tmp, dest)
        .map_err(|err| map_io_backup_err(&err, err_key, "backup_rename"))?;
    tmp_guard.disarm();
    Ok(())
}

fn run_online_backup(
    src_conn: &Connection,
    tmp_path: &Path,
    err_key: DiagnosticKey,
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
    backup
        .run_to_completion(BACKUP_PAGES_PER_STEP, BACKUP_STEP_PAUSE, None)
        .map_err(|err| map_backup_sqlite_err(err, err_key, "backup_step"))?;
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

fn cleanup_backup_sidecars(tmp_path: &Path) {
    for suffix in ["-journal", "-wal", "-shm"] {
        let sidecar = append_os_suffix(tmp_path, suffix);
        if let Err(err) = std::fs::remove_file(&sidecar)
            && err.kind() != std::io::ErrorKind::NotFound
        {
            tracing::debug!(error = %err, "backup sidecar cleanup skipped");
        }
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
        if let Err(clean) = std::fs::remove_file(&backup_path)
            && clean.kind() != std::io::ErrorKind::NotFound
        {
            tracing::warn!(error = %clean, "could not unlink partial pre-migration backup");
        }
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
    let Some(parent) = db_path.parent() else {
        return;
    };
    let Some(db_name) = db_path.file_name().and_then(|n| n.to_str()) else {
        return;
    };
    let prefix = format!("{db_name}.pre-v");
    let Ok(entries) = std::fs::read_dir(parent) else {
        return;
    };
    let mut backups: Vec<(u32, PathBuf)> = Vec::new();
    for entry in entries.flatten() {
        let name = entry.file_name();
        let Some(name_str) = name.to_str() else {
            continue;
        };
        if let Some(ver_str) = name_str
            .strip_prefix(&prefix)
            .and_then(|rest| rest.strip_suffix(".bak"))
            && let Ok(ver) = ver_str.parse::<u32>()
        {
            backups.push((ver, entry.path()));
        }
    }
    backups.sort_by_key(|a| std::cmp::Reverse(a.0));
    for (_, path) in backups.into_iter().skip(keep_latest) {
        if let Err(err) = std::fs::remove_file(&path)
            && err.kind() != std::io::ErrorKind::NotFound
        {
            tracing::warn!(error = %err, "could not prune pre-migration backup");
        }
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
        if !known.contains(stem) {
            match std::fs::remove_file(&path) {
                Ok(()) => removed = removed.saturating_add(1),
                Err(err) if err.kind() == std::io::ErrorKind::NotFound => {}
                Err(err) => tracing::debug!(error = %err, "could not prune orphaned task log"),
            }
        }
    }
    if removed > 0 {
        tracing::info!(removed, "pruned orphaned task_logs files");
    }
}
