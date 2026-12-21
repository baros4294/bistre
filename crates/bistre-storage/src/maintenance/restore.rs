//! Validated SQLite database restore with pre-restore safety snapshot and rollback.

use std::io::{Read as _, Write as _};
use std::path::{Path, PathBuf};

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, RestoreDatabaseResult, TempFileGuard,
    restrict_file_permissions, unique_sibling_tmp,
};
use rusqlite::{Connection, OptionalExtension};

use crate::backup::vacuum_into_atomic;
use crate::boot_snapshot::health_on;
use crate::durability::{
    ConnectionRole, append_os_suffix, configure_sqlite_connection, enable_fts5_secure_delete,
    harden_sqlite_sidecars, map_sqlite_err, open_writer_connection, storage_downgrade_error,
    verify_db_integrity,
};
use crate::schema::{
    ensure_default_assistant_if_empty, ensure_default_workspace, run_migrations,
    run_reclaim_storage,
};
use crate::{CURRENT_SCHEMA_VERSION, StorageHealth, harness_recovery, now_unix_ms, search};

/// Maximum local `.sqlite3` backup file size accepted for restore (`512 MiB`).
pub(crate) const MAX_RESTORE_DB_BYTES: u64 = 512 * 1024 * 1024;
/// Minimum valid SQLite database header size in bytes.
const MIN_SQLITE_HEADER_BYTES: u64 = 100;
/// Standard 16-byte SQLite 3 file magic header.
const SQLITE_MAGIC: &[u8; 16] = b"SQLite format 3\0";
/// Maximum automatic pre-restore safety snapshots retained beside `bistre.sqlite`.
const KEEP_PRE_RESTORE_BACKUPS: usize = 2;

pub(crate) fn check_restore_size_bounds(len: u64, max_bytes: u64) -> BistreResult<()> {
    if len < MIN_SQLITE_HEADER_BYTES {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "restore_invalid_sqlite_file",
        ));
    }
    check_restore_max_bytes(len, max_bytes)
}

pub(crate) fn check_restore_max_bytes(len: u64, max_bytes: u64) -> BistreResult<()> {
    if len > max_bytes {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "restore_file_too_large",
        ));
    }
    Ok(())
}

/// Validated, migrated staged SQLite file ready to be swapped over the live database.
pub(crate) struct StagedRestore {
    pub(crate) tmp_path: PathBuf,
    pub(crate) guard: TempFileGuard,
}

/// Output of swapping the staged database onto the live writer connection.
pub(crate) struct SwappedRestoreState {
    pub(crate) safety_backup_path: PathBuf,
    pub(crate) health: StorageHealth,
    pub(crate) seed_cursor: u64,
    pub(crate) fts_stale: bool,
}

/// Copies `src_path` into a private sibling temp file, verifies SQLite format, Bistre schema,
/// integrity, and runs additive migrations if the backup is from an older schema version.
pub(crate) fn stage_and_validate_backup(
    src_path: &Path,
    target_db_path: &Path,
) -> BistreResult<StagedRestore> {
    let meta = std::fs::symlink_metadata(src_path).map_err(|err| match err.kind() {
        std::io::ErrorKind::NotFound => BistreError::new(DiagnosticKey::StorageNotFound),
        _ => BistreError::with_detail(DiagnosticKey::StorageIoError, "restore_stat_source"),
    })?;
    if meta.file_type().is_symlink() || !meta.is_file() {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "restore_source_not_regular_file",
        ));
    }
    check_restore_size_bounds(meta.len(), MAX_RESTORE_DB_BYTES)?;

    let tmp_path = unique_sibling_tmp(target_db_path);
    let guard = TempFileGuard::new(tmp_path.clone());
    copy_and_verify_magic(src_path, &tmp_path)?;
    validate_and_migrate_staged(&tmp_path)?;
    Ok(StagedRestore { tmp_path, guard })
}

fn copy_and_verify_magic(src_path: &Path, tmp_path: &Path) -> BistreResult<()> {
    let mut src = std::fs::File::open(src_path)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::StorageIoError, "restore_open_src"))?;
    let mut magic = [0_u8; 16];
    src.read_exact(&mut magic).map_err(|_| {
        BistreError::with_detail(DiagnosticKey::InvalidInput, "restore_invalid_sqlite_file")
    })?;
    if &magic != SQLITE_MAGIC {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "restore_invalid_sqlite_file",
        ));
    }

    let mut dst = std::fs::OpenOptions::new()
        .create_new(true)
        .write(true)
        .open(tmp_path)
        .map_err(|_| {
            BistreError::with_detail(DiagnosticKey::StorageIoError, "restore_create_stage")
        })?;
    restrict_file_permissions(tmp_path)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::StorageIoError, "restore_perms"))?;

    dst.write_all(&magic).map_err(|_| {
        BistreError::with_detail(DiagnosticKey::StorageIoError, "restore_copy_failed")
    })?;
    let remaining_cap = MAX_RESTORE_DB_BYTES.saturating_sub(16);
    let mut bounded = src.take(remaining_cap.saturating_add(1));
    let copied = std::io::copy(&mut bounded, &mut dst).map_err(|_| {
        BistreError::with_detail(DiagnosticKey::StorageIoError, "restore_copy_failed")
    })?;
    check_restore_max_bytes(copied, remaining_cap)?;
    dst.sync_all().map_err(|_| {
        BistreError::with_detail(DiagnosticKey::StorageIoError, "restore_stage_sync")
    })?;
    Ok(())
}

fn validate_and_migrate_staged(staged_path: &Path) -> BistreResult<()> {
    let mut conn = open_writer_connection(staged_path, false)?;
    configure_sqlite_connection(&conn, ConnectionRole::ReadWrite)?;
    let user_version: u32 = conn
        .pragma_query_value(None, "user_version", |row| row.get(0))
        .map_err(map_sqlite_err)?;
    if user_version > CURRENT_SCHEMA_VERSION {
        return Err(storage_downgrade_error(
            user_version,
            CURRENT_SCHEMA_VERSION,
        ));
    }
    if user_version == 0 || !has_core_bistre_tables(&conn)? {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "restore_not_bistre_db",
        ));
    }
    verify_db_integrity(&conn, staged_path)?;
    let _migrated = run_migrations(&mut conn, staged_path)?;
    ensure_default_workspace(&conn)?;
    ensure_default_assistant_if_empty(&conn)?;
    let _stats = run_reclaim_storage(&conn)?;
    // Flush WAL back into the main file so replacing `bistre.sqlite` is a single atomic rename.
    let _mode: String = conn
        .pragma_query_value(None, "journal_mode", |row| row.get(0))
        .map_err(map_sqlite_err)?;
    conn.execute_batch("PRAGMA journal_mode = DELETE;")
        .map_err(map_sqlite_err)?;
    drop(conn);
    remove_sidecars(staged_path);
    std::fs::OpenOptions::new()
        .write(true)
        .open(staged_path)
        .and_then(|f| f.sync_all())
        .map_err(|_| {
            BistreError::with_detail(DiagnosticKey::StorageIoError, "restore_stage_sync")
        })?;
    Ok(())
}

fn has_core_bistre_tables(conn: &Connection) -> BistreResult<bool> {
    for table in ["threads", "nodes", "kv_meta"] {
        let found: Option<String> = conn
            .query_row(
                "SELECT name FROM sqlite_master WHERE type = 'table' AND name = ?1",
                [table],
                |r| r.get(0),
            )
            .optional()
            .map_err(map_sqlite_err)?;
        if found.is_none() {
            return Ok(false);
        }
    }
    Ok(true)
}

/// Saves a pre-restore safety snapshot, swaps the staged DB onto `db_path`, and reopens the
/// writer connection (rolling back from the safety snapshot if swap or reopen fails).
pub(crate) fn swap_live_database(
    writer_conn: &mut Connection,
    db_path: &Path,
    mut staged: StagedRestore,
) -> BistreResult<SwappedRestoreState> {
    let safety_path = append_os_suffix(db_path, &format!(".pre-restore-{}.bak", now_unix_ms()));
    vacuum_into_atomic(writer_conn, &safety_path, DiagnosticKey::StorageIoError)?;

    // Release OS file handles on `db_path` before renaming (required on Windows).
    let placeholder = Connection::open_in_memory().map_err(map_sqlite_err)?;
    let old_conn = core::mem::replace(writer_conn, placeholder);
    drop(old_conn);
    remove_sidecars(db_path);

    if let Err(err) = std::fs::rename(&staged.tmp_path, db_path) {
        tracing::error!(error = %err, "atomic rename during database restore failed; rolling back");
        rollback_from_safety(writer_conn, db_path, &safety_path);
        return Err(BistreError::with_detail(
            DiagnosticKey::StorageIoError,
            "restore_swap_rename",
        ));
    }
    staged.guard.disarm();

    match reopen_restored_writer(db_path) {
        Ok((fresh, health, seed_cursor, fts_stale)) => {
            *writer_conn = fresh;
            harden_sqlite_sidecars(db_path);
            prune_pre_restore_backups(db_path, KEEP_PRE_RESTORE_BACKUPS);
            Ok(SwappedRestoreState {
                safety_backup_path: safety_path,
                health,
                seed_cursor,
                fts_stale,
            })
        }
        Err(err) => {
            tracing::error!(error = %err, "reopening restored database failed; rolling back");
            rollback_from_safety(writer_conn, db_path, &safety_path);
            Err(err)
        }
    }
}

fn reopen_restored_writer(db_path: &Path) -> BistreResult<(Connection, StorageHealth, u64, bool)> {
    let mut fresh = open_writer_connection(db_path, false)?;
    configure_sqlite_connection(&fresh, ConnectionRole::ReadWrite)?;
    fresh.set_prepared_statement_cache_capacity(64);
    verify_db_integrity(&fresh, db_path)?;
    crate::maintenance::post_boot::clear_clean_shutdown_on(&fresh)?;
    crate::maintenance::post_boot::record_full_integrity_verified_on(&fresh, now_unix_ms())?;
    let _fts_sd = enable_fts5_secure_delete(&fresh)?;
    let fts_stale = search::rebuild_stale_search_index(&mut fresh);
    let seed_cursor = harness_recovery::seed_latest_cursor(&fresh)?;
    let health = health_on(&fresh)?;
    Ok((fresh, health, seed_cursor, fts_stale))
}

fn rollback_from_safety(writer_conn: &mut Connection, db_path: &Path, safety_path: &Path) {
    remove_sidecars(db_path);
    if let Err(copy_err) = std::fs::copy(safety_path, db_path) {
        tracing::error!(error = %copy_err, "failed to copy pre-restore safety snapshot during rollback");
    }
    if let Ok(fresh) = open_writer_connection(db_path, false)
        && configure_sqlite_connection(&fresh, ConnectionRole::ReadWrite).is_ok()
    {
        *writer_conn = fresh;
    }
}

fn remove_sidecars(path: &Path) {
    for suffix in ["-wal", "-shm", "-journal"] {
        let sidecar = append_os_suffix(path, suffix);
        if let Err(err) = std::fs::remove_file(&sidecar) {
            tracing::debug!(error = %err, "restore sidecar removal skipped");
        }
    }
}

fn prune_pre_restore_backups(db_path: &Path, keep_latest: usize) {
    let Some(parent) = db_path.parent() else {
        return;
    };
    let Some(db_name) = db_path.file_name().and_then(|n| n.to_str()) else {
        return;
    };
    let prefix = format!("{db_name}.pre-restore-");
    let Ok(entries) = std::fs::read_dir(parent) else {
        return;
    };
    let mut backups: Vec<(i64, PathBuf)> = Vec::new();
    for entry in entries.flatten() {
        let name = entry.file_name();
        let Some(name_str) = name.to_str() else {
            continue;
        };
        if let Some(ts_str) = name_str
            .strip_prefix(&prefix)
            .and_then(|rest| rest.strip_suffix(".bak"))
            && let Ok(ts) = ts_str.parse::<i64>()
        {
            backups.push((ts, entry.path()));
        }
    }
    backups.sort_by_key(|a| std::cmp::Reverse(a.0));
    for (_, path) in backups.into_iter().skip(keep_latest) {
        if let Err(err) = std::fs::remove_file(&path) {
            tracing::debug!(error = %err, "pre-restore backup removal skipped");
        }
    }
}

pub(crate) fn build_restore_result(swapped: &SwappedRestoreState) -> RestoreDatabaseResult {
    RestoreDatabaseResult {
        safety_backup_path: swapped.safety_backup_path.to_string_lossy().into_owned(),
        schema_version: swapped.health.schema_version,
        thread_count: swapped.health.thread_count,
        node_count: swapped.health.node_count,
        restored_attachments: 0,
        restored_providers: 0,
    }
}
