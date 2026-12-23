//! Online backups, live database restore, export, and forensic WAL/FTS5 maintenance.

pub(crate) mod backup;
pub(crate) mod forensic_scrub;
pub(crate) mod fts_repair;
pub(crate) mod post_boot;
pub(crate) mod restore;

use std::path::Path;
use std::sync::Arc;
use std::sync::atomic::Ordering;

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, HtmlExportLocale, NodeRecord, RestoreDatabaseResult,
    ThreadSummary, format_thread_export, lock_or_recover,
};

use crate::durability::{self, map_sqlite_err};
use crate::{CheckpointStats, StorageHandle, now_unix_ms};
use backup::vacuum_into_atomic;

pub use bistre_protocol::{ExportBranchScope, ThreadExportOptions};

impl StorageHandle {
    fn fetch_export_nodes(
        &self,
        thread: &ThreadSummary,
        options: ThreadExportOptions,
        default_all_branches: bool,
    ) -> BistreResult<Vec<NodeRecord>> {
        if options.use_all_branches(default_all_branches) {
            return self.list_nodes(&thread.id);
        }
        match thread.active_head_node_id.as_deref() {
            Some(head) => match self.list_branch(&thread.id, head)? {
                branch if !branch.is_empty() => Ok(branch),
                _ => self.list_nodes(&thread.id),
            },
            None => self.list_nodes(&thread.id),
        }
    }

    /// Exports a conversation thread cleanly as branch-aware Markdown, self-contained HTML5,
    /// or full-DAG v2 portable JSON, stripping volatile provider-opaque keys.
    pub fn export_thread(&self, thread_id: &str, format: &str) -> BistreResult<String> {
        self.export_thread_with_options(thread_id, format, ThreadExportOptions::default())
    }

    /// Exports a conversation thread with explicit branch scope and thinking/tool filters.
    pub fn export_thread_with_options(
        &self,
        thread_id: &str,
        format: &str,
        options: ThreadExportOptions,
    ) -> BistreResult<String> {
        let thread = self
            .get_thread(thread_id)?
            .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
        let nodes =
            self.fetch_export_nodes(&thread, options, format.eq_ignore_ascii_case("json"))?;
        let locale = format.eq_ignore_ascii_case("html").then(|| {
            let tag = match self.load_settings() {
                Ok(settings) => settings.locale,
                Err(err) => {
                    tracing::warn!(%err, "failed to load settings for HTML export; defaulting to en");
                    "en".to_owned()
                }
            };
            HtmlExportLocale::from_locale(&tag)
        });
        format_thread_export(
            thread,
            nodes,
            format,
            options,
            locale.as_ref(),
            now_unix_ms(),
        )
    }

    /// Writes an atomic, WAL-consistent SQLite backup snapshot to `dest_path` using SQLite's
    /// online Backup API through a quiesce-aware pooled reader.
    pub fn backup_database(&self, dest_path: &Path) -> BistreResult<()> {
        vacuum_into_atomic(
            &*self.open_reader()?,
            dest_path,
            DiagnosticKey::ExportFailed,
        )
    }

    /// Stages, validates, and migrates `src_path` into a private sibling temp file without
    /// modifying live state, applying optional `kv_overrides` before sealing.
    pub fn stage_restore_database(
        &self,
        src_path: &Path,
        kv_overrides: &[(&str, &str)],
    ) -> BistreResult<restore::StagedDatabaseRestore> {
        if self.writer_poisoned.load(Ordering::Acquire) {
            return Err(crate::writer_poisoned_error());
        }
        restore::stage_and_validate_backup_with_kv(src_path, &self.db_path, kv_overrides)
    }

    /// Commits a previously staged database restore onto the live database, updating all
    /// writer-derived invariants (`latest_cursor`, `fts_stale`, `fts_secure_delete`).
    pub fn commit_staged_restore(
        &self,
        staged: restore::StagedDatabaseRestore,
    ) -> BistreResult<RestoreDatabaseResult> {
        if self.writer_poisoned.load(Ordering::Acquire) {
            return Err(crate::writer_poisoned_error());
        }
        self.post_boot.cancel_and_join();
        *lock_or_recover(&self.forensic_scrub_deadline, "forensic_scrub_deadline") = None;
        self.fts_repair.clear_deadline();
        let _quiesce = self.read_pool.quiesce();
        self.read_pool.drain_idle();
        let db_path = self.db_path.clone();
        let scrub_deadline = Arc::clone(&self.forensic_scrub_deadline);
        let fts_repair = self.fts_repair.clone();
        let swapped = self.write_conn_slot(move |writer_conn| {
            *lock_or_recover(&scrub_deadline, "forensic_scrub_deadline") = None;
            fts_repair.clear_deadline();
            restore::swap_live_database(writer_conn, &db_path, staged)
        })?;
        self.latest_cursor
            .store(swapped.seed_cursor, Ordering::Release);
        self.fts_stale.store(swapped.fts_stale, Ordering::Release);
        self.write_commits.fetch_add(1, Ordering::Release);
        self.fts_repair
            .set_secure_delete_status(swapped.fts_secure_delete);
        self.has_pre_migration_backups
            .store(true, Ordering::Release);
        if swapped.fts_stale {
            self.schedule_fts_repair();
        }
        self.event_ring.clear();
        Ok(restore::build_restore_result(&swapped))
    }

    /// Validates, migrates if older, saves an automatic pre-restore safety snapshot, and
    /// atomically replaces the live SQLite database from `src_path`.
    pub fn restore_database(&self, src_path: &Path) -> BistreResult<RestoreDatabaseResult> {
        if self.writer_poisoned.load(Ordering::Acquire) {
            return Err(crate::writer_poisoned_error());
        }
        self.post_boot.cancel_and_join();
        let staged = self.stage_restore_database(src_path, &[])?;
        self.commit_staged_restore(staged)
    }

    /// `reclaim_storage()`: flushes any pending forensic scrub, then runs `PRAGMA optimize` and
    /// `wal_checkpoint(TRUNCATE)` (acquiring `ReadPool::quiesce` only around WAL truncation).
    pub fn reclaim_storage(&self) -> BistreResult<CheckpointStats> {
        self.flush_forensic_scrub()?;
        let read_pool = self.read_pool.clone();
        self.write(move |conn| {
            conn.execute_batch("PRAGMA optimize;")
                .map_err(map_sqlite_err)?;
            let _quiesce = read_pool.quiesce();
            durability::checkpoint_truncate_checked_with_pool(conn, 8, Some(&read_pool))
        })
    }

    /// Lightweight WAL-only checkpoint (`PRAGMA wal_checkpoint(TRUNCATE)`) for bounded lifecycle
    /// hooks such as Android FGS `onTimeout`. Skips `flush_forensic_scrub()` and `PRAGMA optimize`
    /// so pending WAL frames flush quickly without detaching heavy maintenance work.
    pub fn checkpoint_wal_lightweight(&self) -> BistreResult<CheckpointStats> {
        let read_pool = self.read_pool.clone();
        self.write(move |conn| {
            let _quiesce = read_pool.quiesce();
            durability::checkpoint_truncate_checked_with_pool(conn, 8, Some(&read_pool))
        })
    }
}
