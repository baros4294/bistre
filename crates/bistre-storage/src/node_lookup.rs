//! Targeted indexed node lookups and lightweight attachment-metadata projections (`impl StorageHandle`).
//!
//! Avoids full-thread `list_nodes` and global non-attachment `provider_meta_json` scans on
//! interactive single-node actions, bounded context masking, and forensic thread cleanup.

use std::collections::{HashMap, HashSet};

use bistre_protocol::{
    BistreError, BistreResult, DagNode, DiagnosticKey, NodeKind, NodeRecord, NodeRole,
};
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
    format!("SELECT id, role FROM nodes WHERE thread_id = ?1 AND id IN ({placeholders})")
}

/// Read-consistent SQLite connection borrow active inside a `BEGIN DEFERRED` read snapshot or
/// a `rusqlite::Transaction`. Private construction ensures multi-query DAG helpers cannot be
/// called with a raw autocommit `&Connection`.
#[derive(Clone, Copy)]
pub(crate) struct SnapshotConn<'a>(&'a Connection);

impl<'a> SnapshotConn<'a> {
    pub(crate) fn from_tx(tx: &'a rusqlite::Transaction<'_>) -> Self {
        Self(tx)
    }
}

impl std::ops::Deref for SnapshotConn<'_> {
    type Target = Connection;

    fn deref(&self) -> &Self::Target {
        self.0
    }
}

/// RAII guard for a `BEGIN DEFERRED` SQLite read snapshot on a [`crate::read_pool::PooledReader`].
///
/// Deterministically closes the read transaction via `COMMIT` on normal completion or `ROLLBACK`
/// on early drop or unwind so pooled readers never leak open read transactions.
pub(crate) struct DeferredSnapshotGuard<'a> {
    conn: crate::read_pool::PooledReader,
    label: &'a str,
    active: bool,
}

impl<'a> DeferredSnapshotGuard<'a> {
    pub(crate) fn begin(
        conn: crate::read_pool::PooledReader,
        label: &'a str,
    ) -> BistreResult<Self> {
        conn.prepare_cached("BEGIN DEFERRED;")
            .and_then(|mut stmt| stmt.execute([]))
            .map_err(map_sqlite_err)?;
        Ok(Self {
            conn,
            label,
            active: true,
        })
    }

    pub(crate) fn snapshot(&self) -> SnapshotConn<'_> {
        SnapshotConn(&self.conn)
    }

    pub(crate) fn finish(mut self) {
        self.active = false;
        let commit_res = self
            .conn
            .prepare_cached("COMMIT;")
            .and_then(|mut stmt| stmt.execute([]));
        if let Err(err) = commit_res {
            tracing::warn!(error = %err, snapshot = self.label, "failed to end read snapshot");
            if !self.conn.is_autocommit()
                && let Err(rb_err) = self
                    .conn
                    .prepare_cached("ROLLBACK;")
                    .and_then(|mut stmt| stmt.execute([]))
            {
                tracing::warn!(
                    error = %rb_err,
                    snapshot = self.label,
                    "failed to roll back read snapshot after commit error"
                );
            }
        }
        if cfg!(target_os = "android")
            && self.label == "boot_snapshot"
            && let Err(err) = self.conn.execute_batch("PRAGMA shrink_memory;")
        {
            tracing::warn!(error = %err, snapshot = self.label, "failed to shrink reader memory");
        }
    }
}

impl Drop for DeferredSnapshotGuard<'_> {
    fn drop(&mut self) {
        if !self.active {
            return;
        }
        self.active = false;
        if !self.conn.is_autocommit()
            && let Err(err) = self
                .conn
                .prepare_cached("ROLLBACK;")
                .and_then(|mut stmt| stmt.execute([]))
        {
            tracing::warn!(
                error = %err,
                snapshot = self.label,
                "failed to roll back read snapshot on drop"
            );
        }
    }
}

pub(crate) fn with_deferred_snapshot<T>(
    storage: &StorageHandle,
    label: &str,
    f: impl FnOnce(SnapshotConn<'_>) -> BistreResult<T>,
) -> BistreResult<T> {
    let guard = DeferredSnapshotGuard::begin(storage.open_reader()?, label)?;
    let result = f(guard.snapshot());
    guard.finish();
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

/// Bounded lookbehind cap used to align a paginated render window to the start of an assistant
/// tool turn so split turns do not duplicate or drop tool steps across pages.
const MAX_TURN_ALIGN_LOOKBEHIND: usize = 64;

/// Consistent single-snapshot payload read by `get_thread_render_projection`.
#[derive(Debug, Clone)]
pub struct RenderProjectionSnapshot {
    pub nodes: Vec<NodeRecord>,
    pub has_earlier: bool,
    pub branch_folds: Vec<DagNode>,
    pub excluded_json: Option<String>,
    pub pinned_context_node_id: Option<String>,
    pub pinned_reply_ids_json: Option<String>,
}

fn is_mid_turn_predecessor(node: &NodeRecord) -> bool {
    match node.role {
        NodeRole::Tool => {
            let Some(meta) = node.provider_meta_json.as_deref() else {
                return true;
            };
            !meta.contains("\"ask_user\"") && !meta.contains("\"exit_plan_mode\"")
        }
        NodeRole::Assistant => {
            node.content.trim().is_empty()
                && node
                    .provider_meta_json
                    .as_deref()
                    .is_some_and(|m| m.contains("\"tool_calls\""))
        }
        _ => false,
    }
}

pub(crate) fn align_turn_boundary_on(
    conn: &Connection,
    thread_id: &str,
    nodes: &mut Vec<NodeRecord>,
    has_earlier: &mut bool,
) -> BistreResult<()> {
    if !*has_earlier {
        return Ok(());
    }
    let Some(oldest) = nodes.first() else {
        return Ok(());
    };
    if !matches!(oldest.role, NodeRole::Tool | NodeRole::Assistant) {
        return Ok(());
    }
    let oldest_id = oldest.id.clone();
    let (earlier, earlier_has_more) = crate::thread_queries::list_nodes_window_on(
        conn,
        thread_id,
        Some(&oldest_id),
        MAX_TURN_ALIGN_LOOKBEHIND,
    )?;
    let mut prepend_count = 0_usize;
    for candidate in earlier.iter().rev() {
        if is_mid_turn_predecessor(candidate) {
            prepend_count += 1;
        } else {
            break;
        }
    }
    if prepend_count > 0 {
        let split_at = earlier.len().saturating_sub(prepend_count);
        let mut aligned = Vec::with_capacity(prepend_count + nodes.len());
        aligned.extend(earlier.into_iter().skip(split_at));
        aligned.append(nodes);
        *nodes = aligned;
        *has_earlier = earlier_has_more || split_at > 0;
    }
    Ok(())
}

pub(crate) fn load_active_branch_folds_on(
    snap: SnapshotConn<'_>,
    thread_id: &str,
    before_node_id: Option<&str>,
    nodes: &[NodeRecord],
) -> BistreResult<Vec<DagNode>> {
    let all_folds = crate::dag::list_dag_nodes_on(snap, thread_id, Some(NodeKind::BranchFold))?;
    if all_folds.is_empty() {
        return Ok(Vec::new());
    }
    let mut fold_slots: Vec<Option<DagNode>> = Vec::with_capacity(all_folds.len());
    let mut fold_map: HashMap<bistre_protocol::NodeId, usize> =
        HashMap::with_capacity(all_folds.len());
    for fold in all_folds {
        let idx = fold_slots.len();
        fold_map.insert(fold.id, idx);
        fold_slots.push(Some(fold));
    }
    let db_head: Option<String> = if before_node_id.is_none() {
        crate::query_opt(
            &snap,
            "SELECT active_head_node_id FROM threads WHERE id = ?1",
            [thread_id],
            |row| row.get::<_, Option<String>>(0),
        )?
        .flatten()
    } else {
        None
    };
    let branch_head: Option<&str> = db_head
        .as_deref()
        .or_else(|| nodes.last().map(|n| n.id.as_str()));
    let mut out = Vec::with_capacity(fold_slots.len());
    if let Some(head) = branch_head {
        let branch_ids =
            crate::thread_queries::list_branch_node_ids_ordered_on(&snap, thread_id, head)?;
        for id in &branch_ids {
            if let Ok(nid) = bistre_protocol::NodeId::parse(id)
                && let Some(&slot_idx) = fold_map.get(&nid)
                && let Some(slot) = fold_slots.get_mut(slot_idx)
                && let Some(fold) = slot.take()
            {
                let is_root_fold = matches!(
                    fold.payload.as_ref(),
                    bistre_protocol::NodePayload::BranchFold {
                        folded_branch_head,
                        ..
                    } if fold.parents.first() == Some(folded_branch_head)
                );
                out.push(fold);
                if is_root_fold {
                    break;
                }
            }
        }
    }
    for node in nodes {
        if let Ok(nid) = bistre_protocol::NodeId::parse(&node.id)
            && let Some(&slot_idx) = fold_map.get(&nid)
            && let Some(slot) = fold_slots.get_mut(slot_idx)
            && let Some(fold) = slot.take()
        {
            out.push(fold);
        }
    }
    bistre_protocol::sort_by_thin(&mut out, &mut |a, b| {
        a.created_at_ms
            .cmp(&b.created_at_ms)
            .then_with(|| a.id.cmp(&b.id))
    });
    Ok(out)
}

fn load_render_projection_snapshot_on(
    snap: SnapshotConn<'_>,
    thread_id: &str,
    before_node_id: Option<&str>,
    from_node_id: Option<&str>,
    limit: usize,
) -> BistreResult<RenderProjectionSnapshot> {
    let (mut nodes, mut has_earlier) = if let Some(anchor) = from_node_id {
        match crate::thread_queries::list_nodes_window_from_on(&snap, thread_id, anchor, limit)? {
            Some(window) => window,
            None => crate::thread_queries::list_nodes_window_on(
                &snap,
                thread_id,
                before_node_id,
                limit,
            )?,
        }
    } else {
        crate::thread_queries::list_nodes_window_on(&snap, thread_id, before_node_id, limit)?
    };
    align_turn_boundary_on(&snap, thread_id, &mut nodes, &mut has_earlier)?;
    let branch_folds = load_active_branch_folds_on(snap, thread_id, before_node_id, &nodes)?;
    let excluded_key = format!("thread_excluded:{thread_id}");
    let context_pin_key = format!("thread_context_start:{thread_id}");
    let pinned_nodes_key = format!("thread_pinned_nodes:{thread_id}");
    let (mut excluded_json, mut pinned_context_node_id, mut pinned_reply_ids_json) =
        (None, None, None);
    let mut stmt = snap
        .prepare_cached("SELECT key, value FROM kv_meta WHERE key IN (?1, ?2, ?3)")
        .map_err(map_sqlite_err)?;
    let mut rows = stmt
        .query(params![&excluded_key, &context_pin_key, &pinned_nodes_key])
        .map_err(map_sqlite_err)?;
    while let Some(row) = rows.next().map_err(map_sqlite_err)? {
        let key = row
            .get_ref(0)
            .and_then(|v| v.as_str().map_err(rusqlite::Error::from))
            .map_err(map_sqlite_err)?;
        let val: String = row.get(1).map_err(map_sqlite_err)?;
        if key == excluded_key {
            excluded_json = Some(val);
        } else if key == context_pin_key {
            pinned_context_node_id = Some(val);
        } else if key == pinned_nodes_key {
            pinned_reply_ids_json = Some(val);
        }
    }
    Ok(RenderProjectionSnapshot {
        nodes,
        has_earlier,
        branch_folds,
        excluded_json,
        pinned_context_node_id,
        pinned_reply_ids_json,
    })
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
        let expected_len = unique_ids.len();
        let bind_vals = std::iter::once(thread_id).chain(unique_ids);
        let reader = self.open_reader()?;
        let mut stmt = reader.prepare_cached(&sql).map_err(map_sqlite_err)?;
        let mut rows = stmt
            .query(params_from_iter(bind_vals))
            .map_err(map_sqlite_err)?;
        let mut out = HashMap::with_capacity(expected_len);
        while let Some(row) = rows.next().map_err(map_sqlite_err)? {
            let id: String = row.get(0).map_err(map_sqlite_err)?;
            let role_raw = row
                .get_ref(1)
                .and_then(|v| v.as_str().map_err(rusqlite::Error::from))
                .map_err(map_sqlite_err)?;
            let role =
                crate::query_util::parse_sql_enum(1, role_raw, NodeRole::try_parse, "node_role")
                    .map_err(map_sqlite_err)?;
            out.insert(id, role);
        }
        Ok(out)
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
        with_deferred_snapshot(self, "live_attachment_refs", |snap| {
            collect_live_attachment_refs_on(&snap)
        })
    }

    /// Loads a bounded node window plus branch folds, context exclusions, and pinned metadata
    /// inside a single `BEGIN DEFERRED` SQLite read snapshot.
    pub fn load_render_projection_snapshot(
        &self,
        thread_id: &str,
        before_node_id: Option<&str>,
        from_node_id: Option<&str>,
        limit: usize,
    ) -> BistreResult<RenderProjectionSnapshot> {
        with_deferred_snapshot(self, "render_projection", |snap| {
            load_render_projection_snapshot_on(snap, thread_id, before_node_id, from_node_id, limit)
        })
    }
}
