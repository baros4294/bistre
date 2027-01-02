//! Crash-safe SQLite online backups (`rusqlite::backup::Backup`), advisory migration locking,
//! native non-UTF-8 path handling, and bounded backup/log retention (`D3-01`, `D3-04`).

use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, ensure_private_dir,
    rename_with_sharing_retry_sync as rename_retry, restrict_file_permissions, sync_file,
    sync_parent_dir, unique_sibling_tmp,
};
use rusqlite::{
    Connection, OpenFlags,
    backup::{Backup, StepResult},
};

use crate::durability::{
    STORAGE_DETAIL_READONLY, StorageErrorKind, append_os_suffix, classify_storage_error,
    err_detail, map_sqlite_err, open_readonly_connection,
};
fn verify_db_quick_check(conn: &Connection, err_key: DiagnosticKey) -> BistreResult<()> {
    let mut stmt = conn
        .prepare("PRAGMA quick_check(1)")
        .map_err(map_sqlite_err)?;
    let mut rows = stmt.query([]).map_err(map_sqlite_err)?;
    let first: Option<String> = rows
        .next()
        .map_err(map_sqlite_err)?
        .map(|row| row.get(0))
        .transpose()
        .map_err(map_sqlite_err)?;
    if first.as_deref() == Some("ok") {
        Ok(())
    } else {
        Err(err_detail(err_key, "backup_quick_check_failed"))
    }
}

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
        .map_err(|_| err_detail(DiagnosticKey::StorageIoError, "migrate_lock_open"))?;
    if let Err(err) = restrict_file_permissions(&lock_path) {
        tracing::debug!(error = %err, "migration lock permission hardening skipped");
    }
    file.lock()
        .map_err(|_| err_detail(DiagnosticKey::StorageBusy, "migrate_lock"))?;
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
/// SQLite's online `rusqlite::backup::Backup` API. Natively supports non-UTF-8 destination paths,
/// enforces `0o600` permissions, runs `PRAGMA quick_check` before rename, fsyncs the destination
/// directory, and unlinks partial outputs on failure including `SQLITE_FULL` / `ENOSPC` (`D3-04`).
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
    let mut tmp_guard = SqliteTempFileGuard::new(tmp.clone());

    run_online_backup_with_budget(conn, &tmp, err_key, max_busy_retries, max_duration)?;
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
    if let Err(err) =
        open_readonly_connection(tmp).and_then(|conn| verify_db_quick_check(&conn, err_key))
    {
        remove_sqlite_sidecars(tmp);
        return Err(err);
    }
    let map_io = |detail| move |err: std::io::Error| map_io_backup_err(&err, err_key, detail);
    restrict_file_permissions(tmp).map_err(map_io("backup_perms"))?;
    sync_file(tmp).map_err(map_io("backup_sync"))?;
    rename_retry(tmp, dest).map_err(map_io("backup_rename"))?;
    sync_parent_dir(dest).map_err(map_io("backup_dir_sync"))
}

pub(crate) fn record_backup_stall(busy_retries: &mut u32, max: u32) -> BistreResult<()> {
    *busy_retries = busy_retries.saturating_add(1);
    (*busy_retries <= max)
        .then_some(())
        .ok_or_else(|| err_detail(DiagnosticKey::StorageBusy, "backup_busy"))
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
    let (mut busy_retries, mut prev_remaining) = (0_u32, None);
    loop {
        if start.elapsed() >= max_duration {
            return Err(err_detail(DiagnosticKey::StorageBusy, "backup_timeout"));
        }
        match backup.step(BACKUP_PAGES_PER_STEP) {
            Ok(StepResult::Done) => return Ok(()),
            Ok(_) => {
                let prev_retries = busy_retries;
                check_backup_progress(
                    &mut prev_remaining,
                    backup.progress().remaining,
                    &mut busy_retries,
                    max_busy_retries,
                )?;
                if busy_retries > prev_retries {
                    std::thread::park_timeout(BACKUP_STEP_PAUSE);
                }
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
}

fn is_fatal_storage_err(err: &BistreError) -> bool {
    matches!(
        classify_storage_error(err),
        StorageErrorKind::StorageDiskFull
            | StorageErrorKind::StorageReadOnly
            | StorageErrorKind::StorageCorrupt
    )
}

fn map_backup_sqlite_err(
    err: rusqlite::Error,
    err_key: DiagnosticKey,
    detail: &str,
) -> BistreError {
    tracing::error!(error = %err, stage = detail, "SQLite online backup failed");
    let mapped = map_sqlite_err(err);
    if is_fatal_storage_err(&mapped) || err_key == DiagnosticKey::ExportFailed {
        mapped
    } else {
        BistreError::with_detail(err_key, detail)
    }
}

pub(crate) fn remove_file_if_exists(path: &Path, context: &str) -> bool {
    match std::fs::remove_file(path) {
        Ok(()) => true,
        Err(err) => {
            if err.kind() != std::io::ErrorKind::NotFound {
                tracing::debug!(error = %err, context, "file removal skipped");
            }
            false
        }
    }
}

pub(crate) fn remove_sqlite_sidecars(path: &Path) {
    for suffix in ["-journal", "-wal", "-shm", ".clean"] {
        remove_file_if_exists(&append_os_suffix(path, suffix), "sqlite_sidecar");
    }
}

/// Removes a temporary SQLite file and its sidecars (`-journal`, `-wal`, `-shm`, `.clean`)
/// on drop unless explicitly disarmed after a successful rename.
#[derive(Debug)]
pub(crate) struct SqliteTempFileGuard {
    path: Option<PathBuf>,
}

impl SqliteTempFileGuard {
    pub(crate) const fn new(path: PathBuf) -> Self {
        Self { path: Some(path) }
    }

    pub(crate) fn disarm(&mut self) {
        self.path = None;
    }
}

impl Drop for SqliteTempFileGuard {
    fn drop(&mut self) {
        if let Some(path) = self.path.take() {
            remove_file_if_exists(&path, "sqlite_temp_file");
            remove_sqlite_sidecars(&path);
        }
    }
}

fn map_io_backup_err(
    err: &std::io::Error,
    fallback_key: DiagnosticKey,
    detail: &str,
) -> BistreError {
    use std::io::ErrorKind as K;
    if err.kind() == K::StorageFull || matches!(err.raw_os_error(), Some(28 | 112)) {
        BistreError::with_detail(DiagnosticKey::StorageDiskFull, detail)
    } else if matches!(err.kind(), K::PermissionDenied | K::ReadOnlyFilesystem) {
        BistreError::with_detail(DiagnosticKey::StorageIoError, STORAGE_DETAIL_READONLY)
    } else {
        BistreError::with_detail(fallback_key, detail)
    }
}

fn for_each_sibling_entry(db_path: &Path, mut visit: impl FnMut(&str, PathBuf)) {
    let Some(parent) = db_path.parent() else {
        return;
    };
    let Ok(entries) = std::fs::read_dir(parent) else {
        return;
    };
    for entry in entries.flatten() {
        let name = entry.file_name();
        if let Some(name_str) = name.to_str() {
            visit(name_str, entry.path());
        }
    }
}

/// Removes sibling `<db_name><infix><number>.bak` backups beyond `keep_latest`.
pub(crate) fn prune_numbered_backups(db_path: &Path, infix: &str, keep_latest: usize) {
    let Some(db_name) = db_path.file_name().and_then(|n| n.to_str()) else {
        return;
    };
    let prefix = format!("{db_name}{infix}");
    let mut backups: Vec<(u64, PathBuf)> = Vec::new();
    for_each_sibling_entry(db_path, |name_str, path| {
        if let Some(id_str) = name_str
            .strip_prefix(&prefix)
            .and_then(|rest| rest.strip_suffix(".bak"))
            && let Ok(id) = id_str.parse::<u64>()
        {
            backups.push((id, path));
        }
    });
    bistre_protocol::sort_by_thin(&mut backups, &mut |a, b| b.0.cmp(&a.0));
    for (_, path) in backups.into_iter().skip(keep_latest) {
        remove_file_if_exists(&path, "retained_backup");
    }
}
