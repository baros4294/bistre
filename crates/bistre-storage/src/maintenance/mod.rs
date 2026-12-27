//! Online backups, live database restore, export, and WAL checkpoint maintenance.

pub(crate) mod backup;
pub(crate) mod restore;

use std::path::Path;
use std::sync::atomic::Ordering;

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, HtmlExportLocale, NodeRecord, RestoreDatabaseResult,
    ThreadSummary, format_thread_export,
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
            Some(head) => match self.list_unfolded_export_branch(&thread.id, head)? {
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

    /// Stages, validates, and verifies `src_path` into a private sibling temp file without
    /// modifying live state, applying optional `kv_overrides` before sealing.
    pub fn stage_restore_database(
        &self,
        src_path: &Path,
        kv_overrides: &[(&str, &str)],
    ) -> BistreResult<restore::StagedDatabaseRestore> {
        if self.shared.writer_poisoned.load(Ordering::Acquire) {
            return Err(crate::writer_poisoned_error());
        }
        restore::stage_backup_with_kv(src_path, &self.db_path, kv_overrides)
    }

    /// Commits a previously staged database restore onto the live database.
    pub fn commit_staged_restore(
        &self,
        staged: restore::StagedDatabaseRestore,
    ) -> BistreResult<RestoreDatabaseResult> {
        if self.shared.writer_poisoned.load(Ordering::Acquire) {
            return Err(crate::writer_poisoned_error());
        }
        let _quiesce = self.read_pool.quiesce();
        self.read_pool.drain_idle();
        let db_path = std::sync::Arc::clone(&self.db_path);
        let shared = std::sync::Arc::clone(&self.shared);
        let swapped = self.write_conn_slot(move |writer_conn| {
            let swapped = restore::swap_live_database(writer_conn, &db_path, staged)?;
            shared.event_ring.clear();
            shared.fts_stale.store(swapped.fts_stale, Ordering::Release);
            shared
                .cjk_index_active
                .store(!swapped.fts_stale, Ordering::Release);
            let seq = shared.restore_seq.load(Ordering::Relaxed);
            shared
                .restore_seq
                .store(seq.wrapping_add(1), Ordering::Release);
            std::sync::atomic::fence(Ordering::Release);
            shared.storage_epoch.fetch_add(1, Ordering::Release);
            shared
                .latest_cursor
                .store(swapped.seed_cursor, Ordering::Release);
            shared
                .restore_seq
                .store(seq.wrapping_add(2), Ordering::Release);
            shared.write_commits.fetch_add(1, Ordering::Release);
            Ok(swapped)
        })?;
        Ok(restore::build_restore_result(&swapped))
    }

    /// Validates, saves an automatic pre-restore safety snapshot, and atomically replaces the
    /// live SQLite database from `src_path`.
    pub fn restore_database(&self, src_path: &Path) -> BistreResult<RestoreDatabaseResult> {
        let staged = self.stage_restore_database(src_path, &[])?;
        self.commit_staged_restore(staged)
    }

    fn checkpoint_wal(&self, optimize: bool) -> BistreResult<CheckpointStats> {
        let read_pool = self.read_pool.clone();
        self.write(move |conn| {
            if optimize {
                conn.execute_batch("PRAGMA optimize;")
                    .map_err(map_sqlite_err)?;
            }
            let _quiesce = read_pool.quiesce();
            durability::checkpoint_truncate_checked_with_pool(conn, 8, Some(&read_pool))
        })
    }

    /// Runs `PRAGMA optimize` and `wal_checkpoint(TRUNCATE)` (acquiring `ReadPool::quiesce`
    /// around WAL truncation).
    pub fn reclaim_storage(&self) -> BistreResult<CheckpointStats> {
        self.checkpoint_wal(true)
    }

    /// Lightweight WAL-only checkpoint (`PRAGMA wal_checkpoint(TRUNCATE)`) for bounded lifecycle
    /// hooks such as Android FGS `onTimeout`.
    pub fn checkpoint_wal_lightweight(&self) -> BistreResult<CheckpointStats> {
        self.checkpoint_wal(false)
    }
}
