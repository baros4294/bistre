//! Validated SQLite database restore with pre-restore safety snapshot and rollback.

use std::io::{Read as _, Write as _};
use std::path::{Path, PathBuf};

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, RestoreDatabaseResult, open_private_new_file,
    rename_with_sharing_retry_sync, sync_file, sync_parent_dir, unique_sibling_tmp,
};
use rusqlite::Connection;

use crate::backup::{
    SqliteTempFileGuard, prune_numbered_backups, remove_sqlite_sidecars, vacuum_into_atomic,
};
use crate::boot_snapshot::{health_cursor_on, set_kv_meta_on};
use crate::durability::{
    append_os_suffix, enable_fts5_secure_delete, err_detail, exec_batch, fts_table_exists,
    harden_sqlite_sidecars, not_found, open_configured_writer, open_isolated_readonly_conn,
    remove_clean_shutdown_sentinel, verify_db_integrity,
};
use crate::maintenance::schema_audit::audit_staged_schema;
use crate::schema::{ensure_default_asst_if_empty, run_migrations, run_reclaim_storage};
use crate::{StorageHealth, now_unix_ms, query_all, search};

/// Maximum local `.sqlite3` backup file size accepted for restore (`512 MiB`).
pub(crate) const MAX_RESTORE_DB_BYTES: u64 = 512 * 1024 * 1024;
/// Minimum valid SQLite database header size in bytes.
const MIN_SQLITE_HEADER_BYTES: u64 = 100;
/// Standard 16-byte SQLite 3 file magic header.
const SQLITE_MAGIC: &[u8; 16] = b"SQLite format 3\0";
/// Maximum automatic pre-restore safety snapshots retained beside `bistre.sqlite`.
const KEEP_PRE_RESTORE_BACKUPS: usize = 2;

fn io_err(detail: &'static str) -> BistreError {
    err_detail(DiagnosticKey::StorageIoError, detail)
}

fn invalid_err(detail: &'static str) -> BistreError {
    err_detail(DiagnosticKey::InvalidInput, detail)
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

/// Validated, migrated staged database handle for two-phase multi-store restores.
pub struct StagedDatabaseRestore {
    pub(crate) tmp_path: PathBuf,
    pub(crate) guard: SqliteTempFileGuard,
    attachment_digests: Vec<(String, String)>,
}

impl std::fmt::Debug for StagedDatabaseRestore {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("StagedDatabaseRestore")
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
}

/// Opens `src_path` once without following symlinks or Windows reparse points, verifying
/// regular-file status and byte bounds through handle `fstat`.
fn open_restore_source_nofollow(src_path: &Path) -> BistreResult<std::fs::File> {
    #[cfg(unix)]
    let file = {
        use std::os::unix::fs::OpenOptionsExt as _;

        std::fs::OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_NOFOLLOW | libc::O_CLOEXEC | libc::O_NONBLOCK)
            .open(src_path)
            .map_err(|err| {
                if err.kind() == std::io::ErrorKind::NotFound {
                    not_found()
                } else if matches!(
                    err.raw_os_error(),
                    Some(libc::ELOOP | libc::EISDIR | libc::ENXIO)
                ) {
                    invalid_err("restore_source_not_regular_file")
                } else {
                    io_err("restore_open_src")
                }
            })?
    };

    #[cfg(windows)]
    let file = {
        use std::os::windows::fs::OpenOptionsExt as _;

        const FILE_FLAG_OPEN_REPARSE_POINT: u32 = 0x0020_0000;
        const FILE_FLAG_BACKUP_SEMANTICS: u32 = 0x0200_0000;

        std::fs::OpenOptions::new()
            .read(true)
            .custom_flags(FILE_FLAG_OPEN_REPARSE_POINT | FILE_FLAG_BACKUP_SEMANTICS)
            .open(src_path)
            .map_err(|err| match err.kind() {
                std::io::ErrorKind::NotFound => not_found(),
                _ => io_err("restore_open_src"),
            })?
    };

    #[cfg(not(any(unix, windows)))]
    let file = std::fs::File::open(src_path).map_err(|err| match err.kind() {
        std::io::ErrorKind::NotFound => not_found(),
        _ => io_err("restore_open_src"),
    })?;

    let meta = file.metadata().map_err(|_| io_err("restore_stat_source"))?;
    #[cfg(windows)]
    {
        use std::os::windows::fs::MetadataExt as _;

        const FILE_ATTRIBUTE_REPARSE_POINT: u32 = 0x0000_0400;
        if (meta.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT) != 0 {
            return Err(invalid_err("restore_source_not_regular_file"));
        }
    }
    if !meta.is_file() {
        return Err(invalid_err("restore_source_not_regular_file"));
    }
    check_restore_size_bounds(meta.len(), MAX_RESTORE_DB_BYTES)?;
    Ok(file)
}

/// Copies `src_path` into a private sibling temp file, validates and migrates it in staged mode,
/// applies any `kv_overrides` before sealing, and returns its `attachments.sha256` digests.
pub(crate) fn stage_backup_with_kv(
    src_path: &Path,
    target_db_path: &Path,
    kv_overrides: &[(&str, &str)],
) -> BistreResult<StagedDatabaseRestore> {
    let mut src = open_restore_source_nofollow(src_path)?;

    let tmp_path = unique_sibling_tmp(target_db_path);
    let guard = SqliteTempFileGuard::new(tmp_path.clone());
    copy_verify_magic(&mut src, &tmp_path)?;
    let attachment_digests = validate_migrate_staged(&tmp_path, kv_overrides)?;
    Ok(StagedDatabaseRestore {
        tmp_path,
        guard,
        attachment_digests,
    })
}

fn copy_verify_magic(src: &mut std::fs::File, tmp_path: &Path) -> BistreResult<()> {
    let mut magic = [0_u8; 16];
    src.read_exact(&mut magic)
        .map_err(|_| invalid_err("restore_invalid_sqlite_file"))?;
    if &magic != SQLITE_MAGIC {
        return Err(invalid_err("restore_invalid_sqlite_file"));
    }

    let mut dst = open_private_new_file(tmp_path).map_err(|_| io_err("restore_create_stage"))?;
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

fn validate_migrate_staged(
    staged_path: &Path,
    kv_overrides: &[(&str, &str)],
) -> BistreResult<Vec<(String, String)>> {
    {
        let ro_conn = open_isolated_readonly_conn(staged_path)?;
        audit_staged_schema(&ro_conn)?;
        verify_db_integrity(&ro_conn, staged_path)?;
    }
    let mut conn = open_configured_writer(staged_path, false)?;
    let _migrated = run_migrations(&mut conn, staged_path, true)?;
    ensure_default_asst_if_empty(&conn)?;
    for (key, value) in kv_overrides {
        set_kv_meta_on(&conn, key, value)?;
    }
    let attachment_digests = read_attachment_digests(&conn)?;
    let _stats = run_reclaim_storage(&conn)?;
    // Flush WAL back into the main file so replacing `bistre.sqlite` is a single atomic rename.
    exec_batch(&conn, "PRAGMA journal_mode = DELETE;")?;
    drop(conn);
    remove_sqlite_sidecars(staged_path);
    sync_file(staged_path).map_err(|_| io_err("restore_stage_sync"))?;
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

/// Saves a pre-restore safety snapshot, swaps the staged DB onto `db_path`, and reopens the
/// writer connection (rolling back from the safety snapshot if swap or reopen fails).
pub(crate) fn swap_live_database(
    writer_conn: &mut Option<Connection>,
    db_path: &Path,
    staged: StagedDatabaseRestore,
) -> BistreResult<SwappedRestoreState> {
    swap_live_database_with_rename(writer_conn, db_path, staged, |src, dst, _| {
        rename_with_sharing_retry_sync(src, dst)
    })
}

pub(crate) fn swap_live_database_with_rename(
    writer_conn: &mut Option<Connection>,
    db_path: &Path,
    mut staged: StagedDatabaseRestore,
    rename_fn: impl FnOnce(&Path, &Path, &Path) -> std::io::Result<()>,
) -> BistreResult<SwappedRestoreState> {
    let safety_path = append_os_suffix(db_path, &format!(".pre-restore-{}.bak", now_unix_ms()));
    {
        let conn = writer_conn
            .as_ref()
            .ok_or_else(crate::writer_poisoned_error)?;
        vacuum_into_atomic(conn, &safety_path, DiagnosticKey::StorageIoError)?;
    }

    // Release OS file handles on `db_path` before renaming (required on Windows), then remove
    // stale `-wal`/`-shm` sidecars BEFORE the rename so a crash right after rename can never
    // replay pre-restore WAL frames onto the restored DB (rollback restores from `safety_path`).
    drop(writer_conn.take());
    remove_sqlite_sidecars(db_path);
    remove_clean_shutdown_sentinel(db_path);

    let swap_res = rename_fn(&staged.tmp_path, db_path, &safety_path)
        .map_err(|err| (err, "restore_swap_rename"))
        .and_then(|()| {
            staged.guard.disarm();
            sync_parent_dir(db_path).map_err(|err| (err, "restore_swap_dir_sync"))
        });
    if let Err((err, detail)) = swap_res {
        tracing::error!(error = %err, detail, "database restore swap failed; rolling back");
        return finish_swap_failure(writer_conn, db_path, &safety_path, io_err(detail));
    }

    match reopen_restored_writer(db_path) {
        Ok((fresh, health, seed_cursor, fts_stale)) => {
            *writer_conn = Some(fresh);
            harden_sqlite_sidecars(db_path);
            prune_numbered_backups(db_path, ".pre-restore-", KEEP_PRE_RESTORE_BACKUPS);
            Ok(SwappedRestoreState {
                safety_backup_path: safety_path,
                health,
                seed_cursor,
                fts_stale,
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

fn reopen_restored_writer(db_path: &Path) -> BistreResult<(Connection, StorageHealth, u64, bool)> {
    remove_clean_shutdown_sentinel(db_path);
    let mut fresh = open_configured_writer(db_path, false)?;
    verify_db_integrity(&fresh, db_path)?;
    // Rebuild stale FTS5 indexes BEFORE enabling `secure-delete = 1` so rebuild never resets it.
    let fts_stale = search::rebuild_stale_search_index(&mut fresh);
    let secure_delete_enabled = enable_fts5_secure_delete(&fresh)?;
    tracing::debug!(?secure_delete_enabled, "reopened restored storage writer");
    let (health, seed_cursor) = health_cursor_on(&fresh)?;
    Ok((fresh, health, seed_cursor, fts_stale))
}

fn rollback_from_safety(db_path: &Path, safety_path: &Path) -> BistreResult<Connection> {
    let map_rb = |stage: &'static str| {
        move |err: std::io::Error| {
            tracing::error!(error = %err, stage, "database restore rollback step failed");
            io_err("restore_rollback_copy")
        }
    };
    let mut src = std::fs::File::open(safety_path).map_err(map_rb("open_safety"))?;
    let tmp = unique_sibling_tmp(db_path);
    let mut guard = SqliteTempFileGuard::new(tmp.clone());
    let mut dst = open_private_new_file(&tmp).map_err(map_rb("create_tmp"))?;
    std::io::copy(&mut src, &mut dst).map_err(map_rb("copy_safety"))?;
    dst.sync_all().map_err(map_rb("sync_tmp"))?;
    drop(dst);
    rename_with_sharing_retry_sync(&tmp, db_path).map_err(map_rb("rename_live"))?;
    guard.disarm();
    sync_parent_dir(db_path).map_err(map_rb("sync_parent_dir"))?;
    remove_sqlite_sidecars(db_path);
    remove_clean_shutdown_sentinel(db_path);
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
