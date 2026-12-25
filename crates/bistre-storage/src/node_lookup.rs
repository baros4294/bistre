//! Targeted indexed node lookups and lightweight attachment-metadata projections (`impl StorageHandle`).
//!
//! Avoids full-thread `list_nodes` and global non-attachment `provider_meta_json` scans on
//! interactive single-node actions, bounded context masking, and forensic thread cleanup.

use std::collections::{HashMap, HashSet};

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, NodeRecord, NodeRole};
use rusqlite::{Connection, params, params_from_iter};

use crate::StorageHandle;
use crate::durability::map_sqlite_err;
use crate::thread_queries::collect_non_empty_strings;
use crate::thread_repo::map_node_row;

pub use bistre_protocol::{LiveAttachmentRefs, MAX_NODE_ROLE_LOOKUP_IDS};

/// Indexed SQL used by [`StorageHandle::list_thread_attachment_meta_jsons`].
pub(crate) const LIST_THREAD_ATTACHMENT_META_SQL: &str = "SELECT provider_meta_json FROM nodes
 WHERE thread_id = ?1 AND instr(provider_meta_json, '\"attachments\"') > 0";

/// Indexed SQL used by live attachment/storage reference collectors on `nodes`.
pub(crate) const COLLECT_LIVE_NODE_ATTACHMENT_META_SQL: &str =
    "SELECT provider_meta_json FROM nodes WHERE instr(provider_meta_json, '\"attachments\"') > 0";

/// Indexed SQL used by [`StorageHandle::list_nodes_with_files`].
pub(crate) const LIST_NODES_WITH_FILES_SQL: &str =
    "SELECT id, thread_id, parent_id, role, provider_meta_json, created_at_ms
     FROM nodes WHERE thread_id = ?1 AND instr(provider_meta_json, '\"attachments\"') > 0
     ORDER BY rowid DESC LIMIT ?2";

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

/// Builds the indexed `IN (?2, ...)` SQL used by [`StorageHandle::get_node_roles`].
pub(crate) fn node_roles_lookup_sql(id_count: usize) -> String {
    let placeholders = (2..=id_count + 1)
        .map(|i| format!("?{i}"))
        .collect::<Vec<_>>()
        .join(", ");
    format!("SELECT id, role FROM nodes WHERE id IN ({placeholders}) AND +thread_id = ?1")
}

pub(crate) fn with_deferred_snapshot<T>(
    storage: &StorageHandle,
    label: &str,
    f: impl FnOnce(&Connection) -> BistreResult<T>,
) -> BistreResult<T> {
    let conn = storage.open_reader()?;
    conn.execute_batch("BEGIN DEFERRED;")
        .map_err(map_sqlite_err)?;
    let result = f(&conn);
    let end_sql = match (cfg!(target_os = "android"), label) {
        (true, "boot_snapshot") => "COMMIT; PRAGMA shrink_memory;",
        _ => "COMMIT;",
    };
    if let Err(err) = conn.execute_batch(end_sql) {
        tracing::warn!(error = %err, snapshot = label, "failed to end read snapshot");
    }
    result
}

/// Trims, drops empty entries, and deduplicates node IDs while preserving first-seen order.
pub(crate) fn dedup_node_ids<'a>(node_ids: &[&'a str]) -> Vec<&'a str> {
    let mut seen = HashSet::with_capacity(node_ids.len());
    node_ids
        .iter()
        .map(|s| s.trim())
        .filter(|s| !s.is_empty() && seen.insert(*s))
        .collect()
}

impl StorageHandle {
    /// Fetches a single DAG node by `(thread_id, node_id)` using the unique index on `nodes(id)`.
    pub fn get_node(&self, thread_id: &str, node_id: &str) -> BistreResult<Option<NodeRecord>> {
        crate::query_opt(
            &*self.open_reader()?,
            "SELECT id, thread_id, parent_id, role, content, provider_meta_json, created_at_ms FROM nodes WHERE id = ?1 AND thread_id = ?2",
            params![node_id, thread_id],
            map_node_row,
        )
    }

    /// Fetches only `(id, role)` for up to [`MAX_NODE_ROLE_LOOKUP_IDS`] requested node IDs within
    /// `thread_id` using the unique index on `nodes(id)`.
    pub fn get_node_roles(
        &self,
        thread_id: &str,
        node_ids: &[&str],
    ) -> BistreResult<HashMap<String, NodeRole>> {
        if node_ids.len() > MAX_NODE_ROLE_LOOKUP_IDS {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "node_ids_limit",
            ));
        }
        let unique_ids = dedup_node_ids(node_ids);
        if unique_ids.is_empty() {
            return Ok(HashMap::new());
        }
        let sql = node_roles_lookup_sql(unique_ids.len());
        let bind_vals = std::iter::once(thread_id).chain(unique_ids);
        let pairs = crate::query_all(
            &*self.open_reader()?,
            &sql,
            params_from_iter(bind_vals),
            |row| {
                Ok((
                    row.get::<_, String>(0)?,
                    NodeRole::parse(&row.get::<_, String>(1)?),
                ))
            },
        )?;
        Ok(pairs.into_iter().collect())
    }

    /// Lists raw `provider_meta_json` strings for nodes in `thread_id` that carry attachments,
    /// skipping `content` and non-attachment rows.
    pub fn list_thread_attachment_meta_jsons(&self, thread_id: &str) -> BistreResult<Vec<String>> {
        crate::query_all(
            &*self.open_reader()?,
            LIST_THREAD_ATTACHMENT_META_SQL,
            [thread_id],
            |r| r.get(0),
        )
    }

    /// Collects live attachment relative paths and attachment-bearing node metadata JSON across
    /// the database inside a single consistent `BEGIN DEFERRED` snapshot.
    pub fn collect_live_attachment_refs(&self) -> BistreResult<LiveAttachmentRefs> {
        with_deferred_snapshot(
            self,
            "live_attachment_refs",
            collect_live_attachment_refs_on,
        )
    }
}
