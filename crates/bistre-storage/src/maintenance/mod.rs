//! Online backups, live database restore, export, and forensic WAL/FTS5 maintenance.

pub(crate) mod backup;
pub(crate) mod forensic_scrub;
pub(crate) mod post_boot;
pub(crate) mod restore;

use std::path::Path;
use std::sync::atomic::Ordering;

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, NodeRole, RestoreDatabaseResult};
use rusqlite::{Connection, OpenFlags};

use crate::durability::{self, map_sqlite_err};
use crate::{CheckpointStats, StorageHandle, now_unix_ms};
use backup::vacuum_into_atomic;

impl StorageHandle {
    /// Exports a conversation thread cleanly as Markdown or JSON, stripping volatile
    /// provider-opaque keys (`A-070`).
    pub fn export_thread(&self, thread_id: &str, format: &str) -> BistreResult<String> {
        let thread = self
            .get_thread(thread_id)?
            .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
        let nodes = self.list_nodes(thread_id)?;
        if format.eq_ignore_ascii_case("json") {
            return durability::format_exported_thread_json(thread, nodes, now_unix_ms());
        }

        let mut md = format!("# {}\n\n", thread.title);
        for node in &nodes {
            // Empty assistant stubs (cancelled before any output) are not part of the transcript.
            if node.role == NodeRole::Assistant && node.content.trim().is_empty() {
                continue;
            }
            let heading = match node.role {
                NodeRole::User => "## You",
                NodeRole::Assistant => "## Assistant",
                NodeRole::System => "## System",
                NodeRole::Tool => "## Tool",
                NodeRole::CompactionSummary => "## Summary",
            };
            md.push_str(heading);
            md.push_str("\n\n");
            md.push_str(node.content.trim());
            md.push_str("\n\n---\n\n");
        }
        Ok(md)
    }

    /// Writes an atomic, WAL-consistent SQLite backup snapshot to `dest_path` using `VACUUM INTO`.
    pub fn backup_database(&self, dest_path: &Path) -> BistreResult<()> {
        // The snapshot comes from its own read-only connection (a consistent WAL read),
        // never the single writer, so runs keep saving while a large backup copies.
        // `query_only` stays off: it would refuse `VACUUM INTO`'s write to the new file.
        // `SQLITE_OPEN_URI` is omitted so raw paths with `?` or `#` open safely (`A-173`).
        let conn = Connection::open_with_flags(
            &self.db_path,
            OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
        )
        .map_err(map_sqlite_err)?;
        conn.busy_timeout(std::time::Duration::from_secs(5))
            .map_err(map_sqlite_err)?;
        vacuum_into_atomic(&conn, dest_path, DiagnosticKey::ExportFailed)
    }

    /// Validates, migrates if older, saves an automatic pre-restore safety snapshot, and
    /// atomically replaces the live SQLite database from `src_path`.
    pub fn restore_database(&self, src_path: &Path) -> BistreResult<RestoreDatabaseResult> {
        let staged = restore::stage_and_validate_backup(src_path, &self.db_path)?;
        let _quiesce = self.read_pool.quiesce();
        let db_path = self.db_path.clone();
        let swapped = self
            .write(move |writer_conn| restore::swap_live_database(writer_conn, &db_path, staged))?;
        self.latest_cursor
            .store(swapped.seed_cursor, Ordering::Release);
        self.fts_stale.store(swapped.fts_stale, Ordering::Release);
        self.event_ring.clear();
        Ok(restore::build_restore_result(&swapped))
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
            durability::checkpoint_truncate_checked(conn, 8)
        })
    }
}
