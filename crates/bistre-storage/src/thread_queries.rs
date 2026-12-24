//! Lightweight read-only SQLite query projections, fork precomputation, and GC reference snapshots.
//!
//! Covers:
//! - Lazy workspace checkpoints (`list_checkpoints_metadata`, `get_checkpoint_blob`)
//! - Batched unread-done summary (`list_unread_done_summary`)
//! - lightweight projections (`list_thread_summary`, `list_pinned_nodes`,
//!   `list_tree_outline`, `list_nodes_window_around`)
//! - single-snapshot live storage reference collection (`collect_live_storage_refs`)
//! - precomputed fork plan outside `BEGIN IMMEDIATE` (`prepare_fork_plan`)

use std::collections::{HashMap, HashSet};

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, MoneyMicros, NodeRecord, NodeRole, ThreadSummary,
};
pub use bistre_protocol::{
    CheckpointMetadata, LiveStorageRefSnapshot, ThreadNodeSummary, TreeOutlineNode, UnreadDoneEntry,
};
use rusqlite::{Connection, params};

use crate::thread_repo::{THREAD_SELECT, map_node_row};
use crate::{MAX_BRANCH_DEPTH, StorageHandle, map_thread_row};

const MAX_PINNED_NODES: usize = 512;
const MAX_CHECKPOINT_LIST: u32 = 500;
const MAX_WINDOW_SIDE: u32 = 250;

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
        let conn = self.open_reader()?;
        let (total_nodes, user_turns, assistant_turns, history_rev): (i64, i64, i64, i64) =
            crate::query_one(
                &conn,
                "SELECT COUNT(*), COALESCE(SUM(CASE WHEN role = 'user' THEN 1 ELSE 0 END), 0), COALESCE(SUM(CASE WHEN role = 'assistant' THEN 1 ELSE 0 END), 0), COALESCE(MAX(rowid), 0) FROM nodes WHERE thread_id = ?1",
                [thread_id],
                |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?)),
            )?;
        let (input_tokens, output_tokens, settled_micros): (i64, i64, i64) = crate::query_one(
            &conn,
            "SELECT COALESCE(SUM(input_tokens), 0), COALESCE(SUM(output_tokens), 0), COALESCE(SUM(cost_micros), 0) FROM wallet_ledger WHERE thread_id = ?1 AND status != 'reserved'",
            [thread_id],
            |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
        )?;
        let pinned_ids = load_pinned_ids(&conn, thread_id)?;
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

    /// Fetches only the pinned nodes of `thread_id` (chronological order) without loading the thread.
    pub fn list_pinned_nodes(&self, thread_id: &str) -> BistreResult<Vec<NodeRecord>> {
        let conn = self.open_reader()?;
        let pinned_ids = load_pinned_ids(&conn, thread_id)?;
        if pinned_ids.is_empty() {
            return Ok(Vec::new());
        }
        let mut by_id: HashMap<String, (i64, NodeRecord)> =
            HashMap::with_capacity(pinned_ids.len());
        for node_id in pinned_ids {
            if let Some((rowid, node)) = crate::query_opt(
                &conn,
                "SELECT id, thread_id, parent_id, role, content, provider_meta_json, created_at_ms, rowid FROM nodes WHERE thread_id = ?1 AND id = ?2",
                params![thread_id, &node_id],
                |row| Ok((row.get(7)?, map_node_row(row)?)),
            )? {
                by_id.insert(node.id.clone(), (rowid, node));
            }
        }
        let mut ordered: Vec<(i64, NodeRecord)> = by_id.into_values().collect();
        ordered.sort_by_key(|(rowid, _)| *rowid);
        Ok(ordered.into_iter().map(|(_, n)| n).collect())
    }

    /// Lists lightweight tree outline entries (omitting full content and metadata).
    pub fn list_tree_outline(&self, thread_id: &str) -> BistreResult<Vec<TreeOutlineNode>> {
        crate::query_all(
            &*self.open_reader()?,
            "SELECT id, parent_id, role, substr(content, 1, 200), created_at_ms FROM nodes WHERE thread_id = ?1 ORDER BY rowid ASC",
            [thread_id],
            |row| {
                Ok(TreeOutlineNode {
                    id: row.get(0)?,
                    parent_id: row.get(1)?,
                    role: NodeRole::parse(&row.get::<_, String>(2)?),
                    preview: row.get(3)?,
                    created_at_ms: row.get(4)?,
                })
            },
        )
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
        let anchor_rowid: i64 = crate::query_opt(
            &conn,
            "SELECT rowid FROM nodes WHERE thread_id = ?1 AND id = ?2",
            params![thread_id, anchor_node_id],
            |row| row.get(0),
        )?
        .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
        let before_cap = i64::from(before.min(MAX_WINDOW_SIDE));
        let after_cap = i64::from(after.min(MAX_WINDOW_SIDE));
        crate::query_all(
            &conn,
            "SELECT id, thread_id, parent_id, role, content, provider_meta_json, created_at_ms FROM ( SELECT rowid, id, thread_id, parent_id, role, content, provider_meta_json, created_at_ms FROM ( SELECT rowid, id, thread_id, parent_id, role, content, provider_meta_json, created_at_ms FROM nodes WHERE thread_id = ?1 AND rowid < ?2 ORDER BY rowid DESC LIMIT ?3 ) UNION ALL SELECT rowid, id, thread_id, parent_id, role, content, provider_meta_json, created_at_ms FROM nodes WHERE thread_id = ?1 AND rowid = ?2 UNION ALL SELECT rowid, id, thread_id, parent_id, role, content, provider_meta_json, created_at_ms FROM ( SELECT rowid, id, thread_id, parent_id, role, content, provider_meta_json, created_at_ms FROM nodes WHERE thread_id = ?1 AND rowid > ?2 ORDER BY rowid ASC LIMIT ?4 ) ) ORDER BY rowid ASC",
            params![thread_id, anchor_rowid, before_cap, after_cap],
            map_node_row,
        )
    }

    /// Reads every live storage reference across `attachments`, `nodes`, `steering_queue`, and
    /// `background_tasks` inside a single consistent SQLite read snapshot.
    pub fn collect_live_storage_refs(&self) -> BistreResult<LiveStorageRefSnapshot> {
        crate::node_lookup::with_deferred_snapshot(self, "live_refs", collect_live_refs_in_snapshot)
    }

    /// Walks the active branch ancestry from `leaf_id` back to the root node (chronological order).
    pub fn list_branch(&self, thread_id: &str, leaf_id: &str) -> BistreResult<Vec<NodeRecord>> {
        list_branch_on(&*self.open_reader()?, thread_id, leaf_id)
    }

    /// Bounded effective-branch projection stopping at the latest `CompactionSummary` and its
    /// `first_kept_node_id`, while preserving any `pinned_start_node_id` prefix verbatim.
    pub fn list_effective_branch(
        &self,
        thread_id: &str,
        leaf_id: &str,
        pinned_start_node_id: Option<&str>,
    ) -> BistreResult<Vec<NodeRecord>> {
        list_effective_branch_on(
            &*self.open_reader()?,
            thread_id,
            leaf_id,
            pinned_start_node_id,
        )
    }
}

pub(crate) fn list_threads_on(
    conn: &Connection,
    workspace_id: Option<&str>,
) -> BistreResult<Vec<ThreadSummary>> {
    crate::query_all(
        conn,
        &format!(
            "{THREAD_SELECT} WHERE (?1 IS NULL OR workspace_id = ?1) ORDER BY is_pinned DESC, updated_at_ms DESC"
        ),
        [workspace_id],
        map_thread_row,
    )
}

pub(crate) fn list_nodes_window_on(
    conn: &Connection,
    thread_id: &str,
    before_node_id: Option<&str>,
    limit: usize,
) -> BistreResult<(Vec<NodeRecord>, bool)> {
    let cap = limit.clamp(1, 500);
    let probe = i64::try_from(cap.saturating_add(1)).unwrap_or(501);
    let before_rowid: i64 = match before_node_id {
        Some(id) => crate::query_opt(
            conn,
            "SELECT rowid FROM nodes WHERE id = ?1 AND thread_id = ?2",
            params![id, thread_id],
            |row| row.get(0),
        )?
        .ok_or_else(|| BistreError::with_detail(DiagnosticKey::StorageNotFound, "window_anchor"))?,
        None => i64::MAX,
    };
    let mut nodes = crate::query_all(
        conn,
        "SELECT id, thread_id, parent_id, role, content, provider_meta_json, created_at_ms FROM nodes WHERE thread_id = ?1 AND rowid < ?2 ORDER BY rowid DESC LIMIT ?3",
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

pub(crate) fn list_branch_on(
    conn: &Connection,
    thread_id: &str,
    leaf_id: &str,
) -> BistreResult<Vec<NodeRecord>> {
    walk_branch_until_on(conn, thread_id, leaf_id, None, None, None)
}

pub(crate) fn clear_frontier_on(conn: &Connection, thread_id: &str) -> BistreResult<()> {
    crate::boot_snapshot::delete_kv_meta_on(
        conn,
        &format!("{}{thread_id}", crate::COMPACTION_FRONTIER_KV_PREFIX),
    )
}

fn walk_branch_until_on(
    conn: &Connection,
    thread_id: &str,
    start_id: &str,
    stop_a: Option<&str>,
    stop_b: Option<&str>,
    stop_role: Option<&str>,
) -> BistreResult<Vec<NodeRecord>> {
    let args = params![
        thread_id,
        start_id,
        MAX_BRANCH_DEPTH,
        stop_a,
        stop_b,
        stop_role
    ];
    let mut nodes = crate::query_all(
        conn,
        "WITH RECURSIVE suffix(id, parent_id, role, depth) AS ( SELECT id, parent_id, role, 0 FROM nodes WHERE id = ?2 AND thread_id = ?1 UNION ALL SELECT n.id, n.parent_id, n.role, s.depth + 1 FROM suffix s JOIN nodes n ON n.id = s.parent_id AND n.thread_id = ?1 WHERE s.parent_id IS NOT NULL AND s.depth < ?3 AND (?4 IS NULL OR s.id != ?4) AND (?5 IS NULL OR s.id != ?5) AND (?6 IS NULL OR s.role != ?6) ) SELECT n.id, n.thread_id, n.parent_id, n.role, n.content, n.provider_meta_json, n.created_at_ms FROM suffix s CROSS JOIN nodes n ON n.id = s.id AND n.thread_id = ?1",
        args,
        map_node_row,
    )?;
    nodes.reverse();
    Ok(nodes)
}

fn node_parent_on(
    conn: &Connection,
    thread_id: &str,
    node_id: &str,
) -> BistreResult<Option<String>> {
    crate::query_opt(
        conn,
        "SELECT COALESCE(parent_id, '') FROM nodes WHERE id = ?1 AND thread_id = ?2",
        params![node_id, thread_id],
        |row| row.get(0),
    )
}

/// Bounded recursive CTE projection that stops at the latest `CompactionSummary` and its
/// `first_kept_node_id`, preserving any `pinned_start_node_id` prefix verbatim so the result
/// is byte-identical to `project_effective_history`.
pub(crate) fn list_effective_branch_on(
    conn: &Connection,
    thread_id: &str,
    leaf_id: &str,
    pin: Option<&str>,
) -> BistreResult<Vec<NodeRecord>> {
    let summary_role = NodeRole::CompactionSummary.as_str();
    let mut suffix = walk_branch_until_on(conn, thread_id, leaf_id, pin, None, Some(summary_role))?;
    if suffix
        .first()
        .is_none_or(|n| n.role != NodeRole::CompactionSummary)
    {
        return Ok(suffix);
    }
    let summary = suffix.remove(0);
    let (first_kept_id, cover_first_id) =
        bistre_protocol::compaction::summary_meta_bounds(summary.provider_meta_json.as_deref());
    let (mut kept_before, mut after) = (Vec::new(), suffix);
    if let Some(kid) = first_kept_id.as_deref().filter(|&k| k != summary.id) {
        if let Some(pos) = after.iter().position(|n| n.id == kid) {
            after = after.split_off(pos);
        } else if let Some(sp) = summary.parent_id.as_deref()
            && node_parent_on(conn, thread_id, kid)?.is_some()
        {
            let pre = walk_branch_until_on(conn, thread_id, sp, Some(kid), pin, None)?;
            if pre.first().is_some_and(|n| n.id == kid) {
                kept_before.extend(
                    pre.into_iter()
                        .filter(|n| n.role != NodeRole::CompactionSummary),
                );
            }
        }
    }
    let mut effective = Vec::with_capacity(1 + kept_before.len() + after.len());
    if let Some(cf) = cover_first_id.as_deref()
        && cf != summary.id
        && pin != Some(cf)
        && !kept_before.iter().chain(&after).any(|n| n.id == cf)
        && let Some(cf_parent) = node_parent_on(conn, thread_id, cf)?.filter(|p| !p.is_empty())
    {
        let prefix = walk_branch_until_on(conn, thread_id, &cf_parent, pin, None, None)?;
        effective.extend(
            prefix
                .into_iter()
                .filter(|n| n.role != NodeRole::CompactionSummary),
        );
    }
    effective.push(summary);
    effective.extend(kept_before);
    effective.extend(after);
    Ok(effective)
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
    let live_att = crate::schema_v20::collect_live_attachment_refs_on(conn)?;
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
