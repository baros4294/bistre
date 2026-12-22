//! Validated SQLite database restore with pre-restore safety snapshot and rollback.

use std::io::{Read as _, Write as _};
use std::path::{Path, PathBuf};

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, RestoreDatabaseResult, TempFileGuard,
    restrict_file_permissions, sync_parent_dir, unique_sibling_tmp,
};
use rusqlite::Connection;

use crate::backup::{prune_numbered_backups, remove_sqlite_sidecars, vacuum_into_atomic};
use crate::boot_snapshot::{health_on, set_kv_meta_on};
use crate::durability::{
    append_os_suffix, enable_fts5_secure_delete, fts_table_exists, harden_sqlite_sidecars,
    map_sqlite_err, open_configured_writer, storage_downgrade_error, verify_db_integrity,
};
use crate::schema::{
    ensure_default_assistant_if_empty, ensure_default_workspace, run_migrations_staged,
    run_reclaim_storage,
};
use crate::{
    CURRENT_SCHEMA_VERSION, StorageHealth, harness_recovery, now_unix_ms, query_all, search,
};

/// Maximum local `.sqlite3` backup file size accepted for restore (`512 MiB`).
pub(crate) const MAX_RESTORE_DB_BYTES: u64 = 512 * 1024 * 1024;
/// Minimum valid SQLite database header size in bytes.
const MIN_SQLITE_HEADER_BYTES: u64 = 100;
/// Standard 16-byte SQLite 3 file magic header.
const SQLITE_MAGIC: &[u8; 16] = b"SQLite format 3\0";
/// Maximum automatic pre-restore safety snapshots retained beside `bistre.sqlite`.
const KEEP_PRE_RESTORE_BACKUPS: usize = 2;

fn io_err(detail: &'static str) -> BistreError {
    BistreError::with_detail(DiagnosticKey::StorageIoError, detail)
}

fn invalid_err(detail: &'static str) -> BistreError {
    BistreError::with_detail(DiagnosticKey::InvalidInput, detail)
}

pub(crate) fn check_restore_size_bounds(len: u64, max_bytes: u64) -> BistreResult<()> {
    if len < MIN_SQLITE_HEADER_BYTES {
        return Err(invalid_err("restore_invalid_sqlite_file"));
    }
    check_restore_max_bytes(len, max_bytes)
}

pub(crate) fn check_restore_max_bytes(len: u64, max_bytes: u64) -> BistreResult<()> {
    if len > max_bytes {
        return Err(invalid_err("restore_file_too_large"));
    }
    Ok(())
}

/// Validated, migrated staged SQLite file ready to be swapped over the live database.
pub(crate) struct StagedRestore {
    pub(crate) tmp_path: PathBuf,
    pub(crate) guard: TempFileGuard,
}

/// Validated, migrated staged database handle for two-phase multi-store restores.
#[derive(Debug)]
pub struct StagedDatabaseRestore {
    pub(crate) staged: StagedRestore,
    attachment_digests: Vec<(String, String)>,
}

impl std::fmt::Debug for StagedRestore {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("StagedRestore")
            .field("tmp_path", &self.tmp_path)
            .finish_non_exhaustive()
    }
}

impl StagedDatabaseRestore {
    /// Returns `(storage_rel_path, sha256)` pairs recorded in the staged DB's `attachments` table.
    #[must_use]
    pub fn attachment_digests(&self) -> &[(String, String)] {
        &self.attachment_digests
    }
}

/// Output of swapping the staged database onto the live writer connection.
pub(crate) struct SwappedRestoreState {
    pub(crate) safety_backup_path: PathBuf,
    pub(crate) health: StorageHealth,
    pub(crate) seed_cursor: u64,
    pub(crate) fts_stale: bool,
    pub(crate) fts_secure_delete: bool,
}

/// Copies `src_path` into a private sibling temp file, verifies SQLite format, Bistre schema,
/// integrity, and runs additive migrations if the backup is from an older schema version.
#[cfg(test)]
pub(crate) fn stage_and_validate_backup(
    src_path: &Path,
    target_db_path: &Path,
) -> BistreResult<StagedRestore> {
    Ok(stage_and_validate_backup_with_kv(src_path, target_db_path, &[])?.staged)
}

/// Copies `src_path` into a private sibling temp file, validates and migrates it in staged mode,
/// applies any `kv_overrides` before sealing, and returns its `attachments.sha256` digests.
pub(crate) fn stage_and_validate_backup_with_kv(
    src_path: &Path,
    target_db_path: &Path,
    kv_overrides: &[(&str, &str)],
) -> BistreResult<StagedDatabaseRestore> {
    let meta = std::fs::symlink_metadata(src_path).map_err(|err| match err.kind() {
        std::io::ErrorKind::NotFound => BistreError::new(DiagnosticKey::StorageNotFound),
        _ => io_err("restore_stat_source"),
    })?;
    if meta.file_type().is_symlink() || !meta.is_file() {
        return Err(invalid_err("restore_source_not_regular_file"));
    }
    check_restore_size_bounds(meta.len(), MAX_RESTORE_DB_BYTES)?;

    let tmp_path = unique_sibling_tmp(target_db_path);
    let guard = TempFileGuard::new(tmp_path.clone());
    copy_and_verify_magic(src_path, &tmp_path)?;
    let attachment_digests = validate_and_migrate_staged(&tmp_path, kv_overrides)?;
    Ok(StagedDatabaseRestore {
        staged: StagedRestore { tmp_path, guard },
        attachment_digests,
    })
}

fn copy_and_verify_magic(src_path: &Path, tmp_path: &Path) -> BistreResult<()> {
    let mut src = std::fs::File::open(src_path).map_err(|_| io_err("restore_open_src"))?;
    let mut magic = [0_u8; 16];
    src.read_exact(&mut magic)
        .map_err(|_| invalid_err("restore_invalid_sqlite_file"))?;
    if &magic != SQLITE_MAGIC {
        return Err(invalid_err("restore_invalid_sqlite_file"));
    }

    let mut dst = open_private_new_file(tmp_path, "restore_create_stage", "restore_perms")?;
    dst.write_all(&magic)
        .map_err(|_| io_err("restore_copy_failed"))?;
    let remaining_cap = MAX_RESTORE_DB_BYTES.saturating_sub(16);
    let mut bounded = src.take(remaining_cap.saturating_add(1));
    let copied =
        std::io::copy(&mut bounded, &mut dst).map_err(|_| io_err("restore_copy_failed"))?;
    check_restore_max_bytes(copied, remaining_cap)?;
    dst.sync_all().map_err(|_| io_err("restore_stage_sync"))?;
    Ok(())
}

fn open_private_new_file(
    path: &Path,
    open_detail: &'static str,
    perm_detail: &'static str,
) -> BistreResult<std::fs::File> {
    let mut opts = std::fs::OpenOptions::new();
    opts.create_new(true).write(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt as _;
        opts.mode(0o600);
    }
    let file = opts.open(path).map_err(|_| io_err(open_detail))?;
    restrict_file_permissions(path).map_err(|_| io_err(perm_detail))?;
    Ok(file)
}

fn validate_and_migrate_staged(
    staged_path: &Path,
    kv_overrides: &[(&str, &str)],
) -> BistreResult<Vec<(String, String)>> {
    let mut conn = open_configured_writer(staged_path, false)?;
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
        return Err(invalid_err("restore_not_bistre_db"));
    }
    verify_db_integrity(&conn, staged_path)?;
    let _migrated = run_migrations_staged(&mut conn, staged_path)?;
    ensure_default_workspace(&conn)?;
    ensure_default_assistant_if_empty(&conn)?;
    for (key, value) in kv_overrides {
        set_kv_meta_on(&conn, key, value)?;
    }
    let attachment_digests = read_attachment_digests(&conn)?;
    let _stats = run_reclaim_storage(&conn)?;
    // Flush WAL back into the main file so replacing `bistre.sqlite` is a single atomic rename.
    let _mode: String = conn
        .pragma_query_value(None, "journal_mode", |row| row.get(0))
        .map_err(map_sqlite_err)?;
    conn.execute_batch("PRAGMA journal_mode = DELETE;")
        .map_err(map_sqlite_err)?;
    drop(conn);
    remove_sqlite_sidecars(staged_path);
    std::fs::OpenOptions::new()
        .write(true)
        .open(staged_path)
        .and_then(|f| f.sync_all())
        .map_err(|_| io_err("restore_stage_sync"))?;
    Ok(attachment_digests)
}

fn read_attachment_digests(conn: &Connection) -> BistreResult<Vec<(String, String)>> {
    if !fts_table_exists(conn, "attachments")? {
        return Ok(Vec::new());
    }
    query_all(
        conn,
        "SELECT storage_rel_path, sha256 FROM attachments WHERE storage_rel_path != '' AND sha256 != ''",
        [],
        |row| Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?)),
    )
}

fn has_core_bistre_tables(conn: &Connection) -> BistreResult<bool> {
    for table in ["threads", "nodes", "kv_meta"] {
        if !fts_table_exists(conn, table)? {
            return Ok(false);
        }
    }
    Ok(true)
}

/// Saves a pre-restore safety snapshot, swaps the staged DB onto `db_path`, and reopens the
/// writer connection (rolling back from the safety snapshot if swap or reopen fails).
pub(crate) fn swap_live_database(
    writer_conn: &mut Option<Connection>,
    db_path: &Path,
    staged: StagedRestore,
) -> BistreResult<SwappedRestoreState> {
    swap_live_database_with_rename(writer_conn, db_path, staged, |src, dst, _| {
        std::fs::rename(src, dst)
    })
}

pub(crate) fn swap_live_database_with_rename(
    writer_conn: &mut Option<Connection>,
    db_path: &Path,
    mut staged: StagedRestore,
    rename_fn: impl FnOnce(&Path, &Path, &Path) -> std::io::Result<()>,
) -> BistreResult<SwappedRestoreState> {
    let safety_path = append_os_suffix(db_path, &format!(".pre-restore-{}.bak", now_unix_ms()));
    {
        let conn = writer_conn
            .as_ref()
            .ok_or_else(crate::writer_poisoned_error)?;
        vacuum_into_atomic(conn, &safety_path, DiagnosticKey::StorageIoError)?;
    }

    // Release OS file handles on `db_path` before renaming (required on Windows).
    // Preserve `-wal`/`-shm` sidecars until the rename succeeds so a failed rename leaves them intact.
    drop(writer_conn.take());

    if let Err(err) = rename_fn(&staged.tmp_path, db_path, &safety_path) {
        tracing::error!(error = %err, "atomic rename during database restore failed; rolling back");
        return finish_swap_failure(
            writer_conn,
            db_path,
            &safety_path,
            io_err("restore_swap_rename"),
        );
    }
    staged.guard.disarm();
    if let Err(err) = sync_parent_dir(db_path) {
        tracing::error!(error = %err, "parent dir fsync after database restore failed; rolling back");
        return finish_swap_failure(
            writer_conn,
            db_path,
            &safety_path,
            io_err("restore_swap_dir_sync"),
        );
    }
    remove_sqlite_sidecars(db_path);

    match reopen_restored_writer(db_path) {
        Ok((fresh, health, seed_cursor, fts_stale, fts_secure_delete)) => {
            *writer_conn = Some(fresh);
            harden_sqlite_sidecars(db_path);
            prune_numbered_backups(db_path, ".pre-restore-", KEEP_PRE_RESTORE_BACKUPS);
            Ok(SwappedRestoreState {
                safety_backup_path: safety_path,
                health,
                seed_cursor,
                fts_stale,
                fts_secure_delete,
            })
        }
        Err(err) => {
            tracing::error!(error = %err, "reopening restored database failed; rolling back");
            finish_swap_failure(writer_conn, db_path, &safety_path, err)
        }
    }
}

fn finish_swap_failure(
    writer_conn: &mut Option<Connection>,
    db_path: &Path,
    safety_path: &Path,
    swap_err: BistreError,
) -> BistreResult<SwappedRestoreState> {
    match rollback_from_safety(db_path, safety_path) {
        Ok(restored) => {
            *writer_conn = Some(restored);
            Err(swap_err)
        }
        Err(rollback_err) => {
            tracing::error!(%swap_err, %rollback_err, "restore rollback failed; poisoning writer");
            Err(rollback_err)
        }
    }
}

fn reopen_restored_writer(
    db_path: &Path,
) -> BistreResult<(Connection, StorageHealth, u64, bool, bool)> {
    let mut fresh = open_configured_writer(db_path, false)?;
    verify_db_integrity(&fresh, db_path)?;
    crate::maintenance::post_boot::clear_clean_shutdown_on(&fresh)?;
    crate::maintenance::post_boot::record_full_integrity_verified_on(&fresh, now_unix_ms())?;
    // Rebuild stale FTS5 indexes BEFORE enabling `secure-delete = 1` so rebuild never resets it.
    let fts_stale = search::rebuild_stale_search_index(&mut fresh);
    let fts_secure_delete = enable_fts5_secure_delete(&fresh)?;
    let seed_cursor = harness_recovery::seed_latest_cursor(&fresh)?;
    let health = health_on(&fresh)?;
    Ok((fresh, health, seed_cursor, fts_stale, fts_secure_delete))
}

fn rollback_from_safety(db_path: &Path, safety_path: &Path) -> BistreResult<Connection> {
    let mut src = std::fs::File::open(safety_path).map_err(|err| {
        tracing::error!(error = %err, "failed to open pre-restore safety snapshot during rollback");
        io_err("restore_rollback_copy")
    })?;
    let tmp = unique_sibling_tmp(db_path);
    let mut guard = TempFileGuard::new(tmp.clone());
    let mut dst = open_private_new_file(&tmp, "restore_rollback_copy", "restore_rollback_copy")?;
    std::io::copy(&mut src, &mut dst).map_err(|err| {
        tracing::error!(error = %err, "failed to copy pre-restore safety snapshot during rollback");
        io_err("restore_rollback_copy")
    })?;
    dst.sync_all().map_err(|err| {
        tracing::error!(error = %err, "failed to sync rollback temp file");
        io_err("restore_rollback_copy")
    })?;
    drop(dst);
    std::fs::rename(&tmp, db_path).map_err(|err| {
        tracing::error!(error = %err, "failed to rename rollback temp file onto live database");
        io_err("restore_rollback_copy")
    })?;
    guard.disarm();
    sync_parent_dir(db_path).map_err(|err| {
        tracing::error!(error = %err, "failed to fsync parent dir after rollback rename");
        io_err("restore_rollback_copy")
    })?;
    remove_sqlite_sidecars(db_path);
    harden_sqlite_sidecars(db_path);
    open_configured_writer(db_path, false)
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
