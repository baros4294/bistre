//! Lightweight read-only SQLite query projections and GC reference snapshots.
//!
//! Covers:
//! - Lazy workspace checkpoints (`list_checkpoints_metadata`, `get_checkpoint_blob`)
//! - Batched unread-done summary (`list_unread_done_summary`)
//! - Lightweight projections (`list_thread_summary`, `list_pinned_nodes`,
//!   `list_tree_outline`, `list_nodes_window_around`)
//! - Single-snapshot live storage reference collection (`collect_live_storage_refs`)

mod branch;

use std::collections::HashSet;

use bistre_protocol::{
    BistreResult, DiagnosticKey, MoneyMicros, NodeRecord, NodeRole, ThreadSummary,
};
pub use bistre_protocol::{
    CheckpointMetadata, LiveStorageRefSnapshot, ThreadNodeSummary, TreeOutlineNode, UnreadDoneEntry,
};
use rusqlite::{Connection, params, params_from_iter};

use crate::durability::{err_detail, not_found};
use crate::thread_repo::map_node_row;
use crate::{StorageHandle, map_thread_row};

#[cfg(test)]
pub(crate) use branch::{
    LIST_BRANCH_NODE_IDS_SQL, LIST_UNFOLDED_RECORDS_SQL, WALK_UNFOLDED_EDGES_SQL,
    WALK_UNFOLDED_NODES_SQL, walk_unfolded_branch_with_limit,
};
pub(crate) use branch::{
    list_branch_node_ids_on, list_branch_node_ids_ordered_on, list_branch_on,
    list_unfolded_branch_records_on, walk_unfolded_branch_on,
};

const MAX_PINNED_NODES: usize = 512;
const MAX_CHECKPOINT_LIST: u32 = 500;
const MAX_WINDOW_SIDE: u32 = 250;
const MAX_NODE_WINDOW_LIMIT: usize = 10_000;

pub(crate) const UNREAD_DONE_SUMMARY_SQL: &str = "SELECT v.thread_id, v.latest_rev, v.viewed_rev, 1 AS has_viewed FROM ( SELECT substr(kv.key, 24) AS thread_id, (SELECT MAX(n.rowid) FROM nodes n WHERE n.thread_id = substr(kv.key, 24)) AS latest_rev, COALESCE(CAST(kv.value AS INTEGER), 0) AS viewed_rev FROM kv_meta kv WHERE kv.key >= 'thread.last_viewed_rev:' AND kv.key < 'thread.last_viewed_rev;' ) v WHERE v.latest_rev > v.viewed_rev AND EXISTS ( SELECT 1 FROM agent_runs ar WHERE ar.thread_id = v.thread_id AND ar.status NOT IN ('running', 'waiting_approval', 'backoff_wait', 'sleep_paused', 'indeterminate_halt', 'cancelled') ) ORDER BY v.latest_rev DESC";

impl StorageHandle {
    /// Lists checkpoint metadata for `thread_id` without reading `pre_image_blob` bytes.
    pub fn list_checkpoints_metadata(
        &self,
        thread_id: &str,
        limit: u32,
    ) -> BistreResult<Vec<CheckpointMetadata>> {
        list_checkpoints_metadata_on(&*self.open_reader()?, thread_id, limit)
    }

    /// Loads only the raw pre-image bytes for one checkpoint when Rewind is invoked.
    pub fn get_checkpoint_blob(&self, checkpoint_id: &str) -> BistreResult<Option<Vec<u8>>> {
        crate::query_opt(
            &*self.open_reader()?,
            "SELECT pre_image_blob FROM workspace_checkpoints WHERE id = ?1",
            [checkpoint_id],
            |row| row.get(0),
        )
    }

    /// Returns every viewed thread with a finished, non-cancelled run whose latest node revision
    /// exceeds `kv_meta['thread.last_viewed_rev:<thread_id>']` in one batched SQL query.
    pub fn list_unread_done_summary(&self) -> BistreResult<Vec<UnreadDoneEntry>> {
        crate::query_all(&*self.open_reader()?, UNREAD_DONE_SUMMARY_SQL, [], |row| {
            Ok(UnreadDoneEntry {
                thread_id: row.get(0)?,
                latest_rev: row.get(1)?,
                last_viewed_rev: row.get(2)?,
                has_viewed_rev: row.get::<_, i64>(3)? != 0,
            })
        })
    }

    /// Returns aggregated counts, token totals, and settled spend for one thread.
    pub fn list_thread_summary(&self, thread_id: &str) -> BistreResult<ThreadNodeSummary> {
        list_thread_summary_on(&*self.open_reader()?, thread_id)
    }

    /// Fetches only the pinned nodes of `thread_id` (chronological order) in one batched query.
    pub fn list_pinned_nodes(&self, thread_id: &str) -> BistreResult<Vec<NodeRecord>> {
        let conn = self.open_reader()?;
        let pinned_ids = load_pinned_ids(&conn, thread_id)?;
        list_pinned_nodes_by_ids_on(&conn, thread_id, &pinned_ids)
    }

    /// Lists lightweight tree outline entries (omitting full content and metadata).
    pub fn list_tree_outline(&self, thread_id: &str) -> BistreResult<Vec<TreeOutlineNode>> {
        list_tree_outline_on(&*self.open_reader()?, thread_id)
    }

    /// Loads a chronological window centered on `anchor_node_id` (`before` older + anchor + `after` newer).
    pub fn list_nodes_window_around(
        &self,
        thread_id: &str,
        anchor_node_id: &str,
        before: u32,
        after: u32,
    ) -> BistreResult<Vec<NodeRecord>> {
        let conn = self.open_reader()?;
        let rowid_sql = "SELECT rowid FROM nodes WHERE thread_id = ?1 AND id = ?2";
        let anchor_rowid: i64 =
            crate::query_opt(&conn, rowid_sql, params![thread_id, anchor_node_id], |r| {
                r.get(0)
            })?
            .ok_or_else(not_found)?;
        let (b, a) = (
            i64::from(before.min(MAX_WINDOW_SIDE)),
            i64::from(after.min(MAX_WINDOW_SIDE)),
        );
        let sql = "SELECT id, thread_id, parent_id, role, content, provider_meta_json, created_at_ms FROM ( SELECT rowid, id, thread_id, parent_id, role, content, provider_meta_json, created_at_ms FROM ( SELECT rowid, id, thread_id, parent_id, role, content, provider_meta_json, created_at_ms FROM nodes WHERE thread_id = ?1 AND rowid < ?2 ORDER BY rowid DESC LIMIT ?3 ) UNION ALL SELECT rowid, id, thread_id, parent_id, role, content, provider_meta_json, created_at_ms FROM nodes WHERE thread_id = ?1 AND rowid = ?2 UNION ALL SELECT rowid, id, thread_id, parent_id, role, content, provider_meta_json, created_at_ms FROM ( SELECT rowid, id, thread_id, parent_id, role, content, provider_meta_json, created_at_ms FROM nodes WHERE thread_id = ?1 AND rowid > ?2 ORDER BY rowid ASC LIMIT ?4 ) ) ORDER BY rowid ASC";
        crate::query_all(
            &conn,
            sql,
            params![thread_id, anchor_rowid, b, a],
            map_node_row,
        )
    }

    /// Reads every live storage reference across `attachments`, `nodes`, `steering_queue`, and
    /// `background_tasks` inside a single consistent SQLite read snapshot.
    pub fn collect_live_storage_refs(&self) -> BistreResult<LiveStorageRefSnapshot> {
        crate::node_lookup::with_deferred_snapshot(self, "live_refs", |snap| {
            collect_live_refs_in_snapshot(&snap)
        })
    }

    /// Walks the active branch ancestry from `leaf_id` back to the root node (chronological order).
    pub fn list_branch(&self, thread_id: &str, leaf_id: &str) -> BistreResult<Vec<NodeRecord>> {
        list_branch_on(&*self.open_reader()?, thread_id, leaf_id)
    }

    /// Walks the active branch ancestry from `leaf_id` back to root, returning only node IDs
    /// without reading `content` or `provider_meta_json`.
    pub fn list_branch_node_ids(
        &self,
        thread_id: &str,
        leaf_id: &str,
    ) -> BistreResult<HashSet<String>> {
        list_branch_node_ids_on(&*self.open_reader()?, thread_id, leaf_id)
    }

    /// Walks the unfolded active branch from `leaf_id` in chronological order, expanding
    /// `BranchFold` spans via `dag_edges` and omitting synthetic `BranchFold` summary rows.
    pub(crate) fn list_unfolded_export_branch(
        &self,
        thread_id: &str,
        leaf_id: &str,
    ) -> BistreResult<Vec<NodeRecord>> {
        crate::node_lookup::with_deferred_snapshot(self, "export_branch", |snap| {
            list_unfolded_branch_records_on(&snap, thread_id, leaf_id)
        })
    }
}

pub(crate) const LIST_THREADS_ALL_SQL: &str = "SELECT id, workspace_id, title, mode, topic, assistant_id, is_pinned, active_head_node_id, provider_id_override, model_id_override, system_prompt_override, temperature_milli, max_output_tokens, top_p_milli, created_at_ms, updated_at_ms FROM threads ORDER BY is_pinned DESC, updated_at_ms DESC";
pub(crate) const LIST_THREADS_BY_WORKSPACE_SQL: &str = "SELECT id, workspace_id, title, mode, topic, assistant_id, is_pinned, active_head_node_id, provider_id_override, model_id_override, system_prompt_override, temperature_milli, max_output_tokens, top_p_milli, created_at_ms, updated_at_ms FROM threads WHERE workspace_id = ?1 ORDER BY is_pinned DESC, updated_at_ms DESC";
const LIST_THREADS_ALL_PAGE_SQL: &str = "SELECT id, workspace_id, title, mode, topic, assistant_id, is_pinned, active_head_node_id, provider_id_override, model_id_override, system_prompt_override, temperature_milli, max_output_tokens, top_p_milli, created_at_ms, updated_at_ms FROM threads ORDER BY is_pinned DESC, updated_at_ms DESC LIMIT ?1 OFFSET ?2";
const LIST_THREADS_BY_WORKSPACE_PAGE_SQL: &str = "SELECT id, workspace_id, title, mode, topic, assistant_id, is_pinned, active_head_node_id, provider_id_override, model_id_override, system_prompt_override, temperature_milli, max_output_tokens, top_p_milli, created_at_ms, updated_at_ms FROM threads WHERE workspace_id = ?1 ORDER BY is_pinned DESC, updated_at_ms DESC LIMIT ?2 OFFSET ?3";

const MAX_THREADS_PAGE_LIMIT: usize = 500;

pub(crate) fn list_threads_on(
    conn: &Connection,
    workspace_id: Option<&str>,
) -> BistreResult<Vec<ThreadSummary>> {
    match workspace_id {
        Some(ws) => crate::query_all(conn, LIST_THREADS_BY_WORKSPACE_SQL, [ws], map_thread_row),
        None => crate::query_all(conn, LIST_THREADS_ALL_SQL, [], map_thread_row),
    }
}

pub(crate) fn list_threads_page_on(
    conn: &Connection,
    workspace_id: Option<&str>,
    limit: usize,
    offset: usize,
) -> BistreResult<Vec<ThreadSummary>> {
    let cap = i64::try_from(limit.clamp(1, MAX_THREADS_PAGE_LIMIT)).unwrap_or(500);
    let skip = i64::try_from(offset).unwrap_or(i64::MAX);
    match workspace_id {
        Some(ws) => crate::query_all(
            conn,
            LIST_THREADS_BY_WORKSPACE_PAGE_SQL,
            params![ws, cap, skip],
            map_thread_row,
        ),
        None => crate::query_all(
            conn,
            LIST_THREADS_ALL_PAGE_SQL,
            params![cap, skip],
            map_thread_row,
        ),
    }
}

pub(crate) fn list_nodes_window_on(
    conn: &Connection,
    thread_id: &str,
    before_node_id: Option<&str>,
    limit: usize,
) -> BistreResult<(Vec<NodeRecord>, bool)> {
    let cap = limit.clamp(1, MAX_NODE_WINDOW_LIMIT);
    let probe = i64::try_from(cap.saturating_add(1)).unwrap_or(10_001);
    let before_rowid: i64 = match before_node_id {
        Some(id) => {
            let q = "SELECT rowid FROM nodes WHERE id = ?1 AND thread_id = ?2";
            crate::query_opt(conn, q, params![id, thread_id], |r| r.get(0))?
                .ok_or_else(|| err_detail(DiagnosticKey::StorageNotFound, "window_anchor"))?
        }
        None => i64::MAX,
    };
    let sql = "SELECT id, thread_id, parent_id, role, content, provider_meta_json, created_at_ms FROM nodes WHERE thread_id = ?1 AND rowid < ?2 ORDER BY rowid DESC LIMIT ?3";
    let mut nodes = crate::query_all(
        conn,
        sql,
        params![thread_id, before_rowid, probe],
        map_node_row,
    )?;
    let has_earlier = nodes.len() > cap;
    if has_earlier {
        nodes.truncate(cap);
    }
    nodes.reverse();
    Ok((nodes, has_earlier))
}

/// Loads all nodes in `thread_id` from `from_node_id` (inclusive) through the newest node,
/// bounded by `MAX_NODE_WINDOW_LIMIT`, returning `None` if `from_node_id` no longer exists.
pub(crate) fn list_nodes_window_from_on(
    conn: &Connection,
    thread_id: &str,
    from_node_id: &str,
    limit: usize,
) -> BistreResult<Option<(Vec<NodeRecord>, bool)>> {
    let Some(from_rowid): Option<i64> = crate::query_opt(
        conn,
        "SELECT rowid FROM nodes WHERE id = ?1 AND thread_id = ?2",
        params![from_node_id, thread_id],
        |r| r.get(0),
    )?
    else {
        return Ok(None);
    };
    let cap = limit.clamp(1, MAX_NODE_WINDOW_LIMIT);
    let probe = i64::try_from(cap.saturating_add(1)).unwrap_or(10_001);
    let sql = "SELECT id, thread_id, parent_id, role, content, provider_meta_json, created_at_ms FROM nodes WHERE thread_id = ?1 AND rowid >= ?2 ORDER BY rowid DESC LIMIT ?3";
    let mut nodes = crate::query_all(
        conn,
        sql,
        params![thread_id, from_rowid, probe],
        map_node_row,
    )?;
    let truncated = nodes.len() > cap;
    if truncated {
        nodes.truncate(cap);
    }
    nodes.reverse();
    let has_earlier = if truncated {
        true
    } else {
        crate::query_opt(
            conn,
            "SELECT 1 FROM nodes WHERE thread_id = ?1 AND rowid < ?2 LIMIT 1",
            params![thread_id, from_rowid],
            |r| r.get::<_, i64>(0),
        )?
        .is_some()
    };
    Ok(Some((nodes, has_earlier)))
}

/// Builds the indexed `IN (?2, ...)` SQL used by [`StorageHandle::list_pinned_nodes`].
pub(crate) fn pinned_nodes_lookup_sql(id_count: usize) -> String {
    let placeholders = (2..=id_count + 1)
        .map(|i| format!("?{i}"))
        .collect::<Vec<_>>()
        .join(", ");
    format!(
        "SELECT id, thread_id, parent_id, role, content, provider_meta_json, created_at_ms FROM nodes WHERE thread_id = ?1 AND id IN ({placeholders}) ORDER BY +rowid ASC"
    )
}

pub(crate) fn list_checkpoints_metadata_on(
    conn: &Connection,
    thread_id: &str,
    limit: u32,
) -> BistreResult<Vec<CheckpointMetadata>> {
    let capped = i64::from(limit.clamp(1, MAX_CHECKPOINT_LIST));
    crate::query_all(
        conn,
        "SELECT id, thread_id, run_id, node_id, file_path, before_blake3, after_blake3, COALESCE(length(pre_image_blob), 0), created_at_ms FROM workspace_checkpoints WHERE thread_id = ?1 ORDER BY created_at_ms DESC LIMIT ?2",
        params![thread_id, capped],
        |row| {
            Ok(CheckpointMetadata {
                id: row.get(0)?,
                thread_id: row.get(1)?,
                run_id: row.get(2)?,
                node_id: row.get(3)?,
                file_path: row.get(4)?,
                before_blake3: row.get(5)?,
                after_blake3: row.get(6)?,
                pre_image_bytes: u64::try_from(row.get::<_, i64>(7)?).unwrap_or(0),
                created_at_ms: row.get(8)?,
            })
        },
    )
}

fn load_pinned_ids(conn: &Connection, thread_id: &str) -> BistreResult<Vec<String>> {
    let key = format!("thread_pinned_nodes:{thread_id}");
    let Some(json) = crate::boot_snapshot::get_kv_meta_on(conn, &key)? else {
        return Ok(Vec::new());
    };
    let parsed: Vec<String> = match serde_json::from_str(&json) {
        Ok(ids) => ids,
        Err(err) => {
            tracing::warn!(error = %err, "malformed thread_pinned_nodes json ignored");
            return Ok(Vec::new());
        }
    };
    let mut seen = HashSet::new();
    let mut out = Vec::new();
    for id in parsed {
        if out.len() >= MAX_PINNED_NODES {
            break;
        }
        if !id.is_empty() && seen.insert(id.clone()) {
            out.push(id);
        }
    }
    Ok(out)
}

pub(crate) fn collect_non_empty_strings<C: FromIterator<String>>(
    conn: &Connection,
    sql: &str,
) -> BistreResult<C> {
    crate::query_all(conn, sql, [], |row| row.get::<_, String>(0))
        .map(|rows| rows.into_iter().collect())
}

fn collect_live_refs_in_snapshot(conn: &Connection) -> BistreResult<LiveStorageRefSnapshot> {
    let live_att = crate::node_lookup::collect_live_attachment_refs_on(conn)?;
    Ok(LiveStorageRefSnapshot {
        attachment_rel_paths: live_att.attachment_rel_paths,
        node_meta_jsons: live_att.node_meta_jsons,
        steering_attachments_jsons: collect_non_empty_strings(
            conn,
            "SELECT attachments_json FROM steering_queue WHERE status != 'cancelled' AND attachments_json != '' AND attachments_json != '[]'",
        )?,
        background_overflow_paths: collect_non_empty_strings(
            conn,
            "SELECT output_overflow_path FROM background_tasks WHERE output_overflow_path IS NOT NULL AND output_overflow_path != ''",
        )?,
    })
}

pub(crate) fn list_thread_summary_on(
    conn: &Connection,
    thread_id: &str,
) -> BistreResult<ThreadNodeSummary> {
    let (total_nodes, user_turns, assistant_turns, history_rev): (i64, i64, i64, i64) =
        crate::query_one(
            conn,
            "SELECT COUNT(*), COALESCE(SUM(CASE WHEN role = 'user' THEN 1 ELSE 0 END), 0), COALESCE(SUM(CASE WHEN role = 'assistant' THEN 1 ELSE 0 END), 0), COALESCE(MAX(rowid), 0) FROM nodes WHERE thread_id = ?1",
            [thread_id],
            |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?)),
        )?;
    let (input_tokens, output_tokens, settled_micros): (i64, i64, i64) = crate::query_one(
        conn,
        "SELECT COALESCE(SUM(input_tokens), 0), COALESCE(SUM(output_tokens), 0), COALESCE(SUM(cost_micros), 0) FROM wallet_ledger WHERE thread_id = ?1 AND status != 'reserved'",
        [thread_id],
        |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
    )?;
    let pinned_ids = load_pinned_ids(conn, thread_id)?;
    Ok(ThreadNodeSummary {
        thread_id: thread_id.to_owned(),
        total_nodes: u64::try_from(total_nodes).unwrap_or(0),
        user_turns: u64::try_from(user_turns).unwrap_or(0),
        assistant_turns: u64::try_from(assistant_turns).unwrap_or(0),
        pinned_count: u64::try_from(pinned_ids.len()).unwrap_or(0),
        total_input_tokens: u64::try_from(input_tokens).unwrap_or(0),
        total_output_tokens: u64::try_from(output_tokens).unwrap_or(0),
        settled_cost_micros: MoneyMicros::from_micros(settled_micros),
        history_rev,
    })
}

pub(crate) fn list_pinned_nodes_by_ids_on(
    conn: &Connection,
    thread_id: &str,
    pinned_ids: &[String],
) -> BistreResult<Vec<NodeRecord>> {
    if pinned_ids.is_empty() {
        return Ok(Vec::new());
    }
    let sql = pinned_nodes_lookup_sql(pinned_ids.len());
    let bind_vals = std::iter::once(thread_id).chain(pinned_ids.iter().map(String::as_str));
    crate::query_all(conn, &sql, params_from_iter(bind_vals), map_node_row)
}

pub(crate) fn list_tree_outline_on(
    conn: &Connection,
    thread_id: &str,
) -> BistreResult<Vec<TreeOutlineNode>> {
    crate::query_all(
        conn,
        "SELECT id, parent_id, role, substr(content, 1, 200), created_at_ms FROM nodes WHERE thread_id = ?1 ORDER BY rowid ASC",
        [thread_id],
        |row| {
            Ok(TreeOutlineNode {
                id: row.get(0)?,
                parent_id: row.get(1)?,
                role: crate::query_util::parse_sql_enum(
                    2,
                    &row.get::<_, String>(2)?,
                    NodeRole::try_parse,
                    "node_role",
                )?,
                preview: row.get(3)?,
                created_at_ms: row.get(4)?,
            })
        },
    )
}
