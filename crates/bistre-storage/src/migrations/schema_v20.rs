//! Idempotent `v19 -> v20` SQLite schema Expand migration and indexed attachment-query helpers.
//!
//! Adds partial index `idx_nodes_attachments_thread_rowid` on `nodes (thread_id, rowid DESC)`
//! filtered by `instr(provider_meta_json, '"attachments"') > 0` so attachment metadata lookups,
//! chat file listings, forensic cleanup, storage GC, and archive export scan only
//! attachment-bearing rows without full-table scans or temp B-tree sorts.

use std::path::Path;

use bistre_protocol::BistreResult;
use rusqlite::Connection;

use crate::{
    LiveAttachmentRefs, durability::map_sqlite_err, thread_queries::collect_non_empty_strings,
};

/// Partial index added by Schema v20 for attachment-bearing `nodes` rows.
#[cfg(test)]
pub(crate) const NODES_ATTACHMENTS_INDEX_NAME: &str = "idx_nodes_attachments_thread_rowid";

/// Indexed SQL used by [`crate::StorageHandle::list_thread_attachment_meta_jsons`].
pub(crate) const LIST_THREAD_ATTACHMENT_META_SQL: &str = "SELECT provider_meta_json FROM nodes
 WHERE thread_id = ?1 AND instr(provider_meta_json, '\"attachments\"') > 0";

/// Indexed SQL used by live attachment/storage reference collectors on `nodes`.
pub(crate) const COLLECT_LIVE_NODE_ATTACHMENT_META_SQL: &str =
    "SELECT provider_meta_json FROM nodes WHERE instr(provider_meta_json, '\"attachments\"') > 0";

/// Indexed SQL used by [`crate::StorageHandle::list_nodes_with_files`].
pub(crate) const LIST_NODES_WITH_FILES_SQL: &str =
    "SELECT id, thread_id, parent_id, role, provider_meta_json, created_at_ms
     FROM nodes WHERE thread_id = ?1 AND instr(provider_meta_json, '\"attachments\"') > 0
     ORDER BY rowid DESC LIMIT ?2";

const SCHEMA_V20_NODES_ATTACHMENTS_INDEX_SQL: &str = r#"
CREATE INDEX IF NOT EXISTS idx_nodes_attachments_thread_rowid
    ON nodes (thread_id, rowid DESC)
    WHERE instr(provider_meta_json, '"attachments"') > 0;
"#;

/// Runs the idempotent `v19 -> v20` migration step when `PRAGMA user_version < 20`.
pub(crate) fn apply_if_needed(conn: &mut Connection, db_path: &Path) -> BistreResult<()> {
    crate::schema::run_tx_migration(conn, db_path, 20, "v19_to_v20", |tx| {
        tx.execute_batch(SCHEMA_V20_NODES_ATTACHMENTS_INDEX_SQL)
            .map_err(map_sqlite_err)
    })
}

/// Collects live `attachments.storage_rel_path` values and attachment-bearing `nodes` metadata
/// JSON inside the caller's read snapshot using `idx_nodes_attachments_thread_rowid`.
pub(crate) fn collect_live_attachment_refs_on(
    conn: &Connection,
) -> BistreResult<LiveAttachmentRefs> {
    Ok(LiveAttachmentRefs {
        attachment_rel_paths: collect_non_empty_strings(
            conn,
            "SELECT storage_rel_path FROM attachments WHERE storage_rel_path != ''",
        )?,
        node_meta_jsons: collect_non_empty_strings(conn, COLLECT_LIVE_NODE_ATTACHMENT_META_SQL)?,
    })
}
