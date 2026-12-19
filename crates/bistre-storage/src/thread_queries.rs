//! Lightweight read-only SQLite query projections, fork precomputation, and GC reference snapshots.
//!
//! Covers:
//! - Lazy workspace checkpoints (`list_checkpoints_metadata`, `get_checkpoint_blob`)
//! - Batched unread-done summary (`list_unread_done_summary`)
//! - `A-076` lightweight projections (`list_thread_summary`, `list_pinned_nodes`,
//!   `list_tree_outline`, `list_nodes_window_around`)
//! - `A-125` single-snapshot live storage reference collection (`collect_live_storage_refs`)
//! - `A-123` precomputed fork plan outside `BEGIN IMMEDIATE` (`prepare_fork_plan`)

use std::collections::{HashMap, HashSet};

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, MoneyMicros, NodeRecord, NodeRole,
};
use rusqlite::{OptionalExtension, params};
use serde::{Deserialize, Serialize};

use crate::StorageHandle;
use crate::durability::map_sqlite_err;
use crate::thread_repo::map_node_row;

const MAX_PINNED_NODES: usize = 512;
const MAX_CHECKPOINT_LIST: u32 = 500;
const MAX_WINDOW_SIDE: u32 = 250;

/// Metadata-only projection of a workspace checkpoint (omits `pre_image_blob`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CheckpointMetadata {
    pub id: String,
    pub thread_id: String,
    pub run_id: Option<String>,
    pub node_id: Option<String>,
    pub file_path: String,
    pub before_blake3: String,
    pub after_blake3: String,
    pub pre_image_bytes: u64,
    pub created_at_ms: i64,
}

/// One thread that has a finished, non-cancelled run newer than its last-viewed revision.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct UnreadDoneEntry {
    pub thread_id: String,
    pub latest_rev: i64,
    pub last_viewed_rev: i64,
}

/// Lightweight thread counts, token usage, and settled spend for inspector and dock UIs (`A-076`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ThreadNodeSummary {
    pub thread_id: String,
    pub total_nodes: u64,
    pub user_turns: u64,
    pub assistant_turns: u64,
    pub pinned_count: u64,
    pub total_input_tokens: u64,
    pub total_output_tokens: u64,
    pub settled_cost_micros: MoneyMicros,
    pub history_rev: i64,
}

/// Compact node entry for tree navigation overlays without full bodies or metadata (`A-076`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TreeOutlineNode {
    pub id: String,
    pub parent_id: Option<String>,
    pub role: NodeRole,
    pub preview: String,
    pub created_at_ms: i64,
}

/// Snapshot of every live storage reference across SQLite tables for safe garbage collection (`A-125`).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct LiveStorageRefSnapshot {
    pub attachment_rel_paths: HashSet<String>,
    pub node_meta_jsons: Vec<String>,
    pub steering_attachments_jsons: Vec<String>,
    pub background_overflow_paths: HashSet<String>,
}

impl StorageHandle {
    /// Lists checkpoint metadata for `thread_id` without reading `pre_image_blob` bytes.
    pub fn list_checkpoints_metadata(
        &self,
        thread_id: &str,
        limit: u32,
    ) -> BistreResult<Vec<CheckpointMetadata>> {
        let conn = self.open_reader()?;
        let capped = i64::from(limit.clamp(1, MAX_CHECKPOINT_LIST));
        let mut stmt = conn
            .prepare_cached(
                "SELECT id, thread_id, run_id, node_id, file_path, before_blake3, after_blake3,
                        COALESCE(length(pre_image_blob), 0), created_at_ms
                 FROM workspace_checkpoints
                 WHERE thread_id = ?1
                 ORDER BY created_at_ms DESC
                 LIMIT ?2",
            )
            .map_err(map_sqlite_err)?;
        let rows = stmt
            .query_map(params![thread_id, capped], |row| {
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
            })
            .map_err(map_sqlite_err)?;
        rows.collect::<Result<Vec<_>, _>>().map_err(map_sqlite_err)
    }

    /// Loads only the raw pre-image bytes for one checkpoint when Rewind is invoked.
    pub fn get_checkpoint_blob(&self, checkpoint_id: &str) -> BistreResult<Option<Vec<u8>>> {
        let conn = self.open_reader()?;
        let mut stmt = conn
            .prepare_cached("SELECT pre_image_blob FROM workspace_checkpoints WHERE id = ?1")
            .map_err(map_sqlite_err)?;
        stmt.query_row([checkpoint_id], |row| row.get::<_, Vec<u8>>(0))
            .optional()
            .map_err(map_sqlite_err)
    }

    /// Returns every thread with a finished, non-cancelled run whose latest node revision
    /// exceeds `kv_meta['thread.last_viewed_rev:<thread_id>']` in one batched SQL query.
    pub fn list_unread_done_summary(&self) -> BistreResult<Vec<UnreadDoneEntry>> {
        let conn = self.open_reader()?;
        let mut stmt = conn
            .prepare_cached(
                "WITH finished_threads AS (
                     SELECT DISTINCT thread_id
                     FROM agent_runs
                     WHERE status NOT IN (
                         'running', 'waiting_approval', 'backoff_wait',
                         'sleep_paused', 'indeterminate_halt', 'cancelled'
                     )
                 ),
                 thread_revs AS (
                     SELECT n.thread_id AS thread_id, MAX(n.rowid) AS latest_rev
                     FROM nodes n
                     JOIN finished_threads ft ON ft.thread_id = n.thread_id
                     GROUP BY n.thread_id
                 )
                 SELECT tr.thread_id,
                        tr.latest_rev,
                        COALESCE(CAST(kv.value AS INTEGER), 0) AS viewed_rev
                 FROM thread_revs tr
                 LEFT JOIN kv_meta kv ON kv.key = 'thread.last_viewed_rev:' || tr.thread_id
                 WHERE tr.latest_rev > COALESCE(CAST(kv.value AS INTEGER), 0)
                 ORDER BY tr.latest_rev DESC",
            )
            .map_err(map_sqlite_err)?;
        let rows = stmt
            .query_map([], |row| {
                Ok(UnreadDoneEntry {
                    thread_id: row.get(0)?,
                    latest_rev: row.get(1)?,
                    last_viewed_rev: row.get(2)?,
                })
            })
            .map_err(map_sqlite_err)?;
        rows.collect::<Result<Vec<_>, _>>().map_err(map_sqlite_err)
    }

    /// Returns aggregated counts, token totals, and settled spend for one thread (`A-076`).
    pub fn list_thread_summary(&self, thread_id: &str) -> BistreResult<ThreadNodeSummary> {
        let conn = self.open_reader()?;
        let (total_nodes, user_turns, assistant_turns, history_rev): (i64, i64, i64, i64) = {
            let mut stmt = conn
                .prepare_cached(
                    "SELECT COUNT(*),
                            COALESCE(SUM(CASE WHEN role = 'user' THEN 1 ELSE 0 END), 0),
                            COALESCE(SUM(CASE WHEN role = 'assistant' THEN 1 ELSE 0 END), 0),
                            COALESCE(MAX(rowid), 0)
                     FROM nodes WHERE thread_id = ?1",
                )
                .map_err(map_sqlite_err)?;
            stmt.query_row([thread_id], |row| {
                Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?))
            })
            .map_err(map_sqlite_err)?
        };
        let (input_tokens, output_tokens, settled_micros): (i64, i64, i64) = {
            let mut stmt = conn
                .prepare_cached(
                    "SELECT COALESCE(SUM(input_tokens), 0),
                            COALESCE(SUM(output_tokens), 0),
                            COALESCE(SUM(cost_micros), 0)
                     FROM wallet_ledger
                     WHERE thread_id = ?1 AND status != 'reserved'",
                )
                .map_err(map_sqlite_err)?;
            stmt.query_row([thread_id], |row| {
                Ok((row.get(0)?, row.get(1)?, row.get(2)?))
            })
            .map_err(map_sqlite_err)?
        };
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

    /// Fetches only the pinned nodes of `thread_id` (chronological order) without loading the thread (`A-076`).
    pub fn list_pinned_nodes(&self, thread_id: &str) -> BistreResult<Vec<NodeRecord>> {
        let conn = self.open_reader()?;
        let pinned_ids = load_pinned_ids(&conn, thread_id)?;
        if pinned_ids.is_empty() {
            return Ok(Vec::new());
        }
        let mut by_id: HashMap<String, (i64, NodeRecord)> =
            HashMap::with_capacity(pinned_ids.len());
        let mut stmt = conn
            .prepare_cached(
                "SELECT rowid, id, thread_id, parent_id, role, content, provider_meta_json, created_at_ms
                 FROM nodes WHERE thread_id = ?1 AND id = ?2",
            )
            .map_err(map_sqlite_err)?;
        for node_id in pinned_ids {
            let found = stmt
                .query_row(params![thread_id, &node_id], |row| {
                    let rowid: i64 = row.get(0)?;
                    let role_raw: String = row.get(4)?;
                    Ok((
                        rowid,
                        NodeRecord {
                            id: row.get(1)?,
                            thread_id: row.get(2)?,
                            parent_id: row.get(3)?,
                            role: NodeRole::parse(&role_raw),
                            content: row.get(5)?,
                            provider_meta_json: row.get(6)?,
                            created_at_ms: row.get(7)?,
                        },
                    ))
                })
                .optional()
                .map_err(map_sqlite_err)?;
            if let Some((rowid, node)) = found {
                by_id.insert(node.id.clone(), (rowid, node));
            }
        }
        let mut ordered: Vec<(i64, NodeRecord)> = by_id.into_values().collect();
        ordered.sort_by_key(|(rowid, _)| *rowid);
        Ok(ordered.into_iter().map(|(_, n)| n).collect())
    }

    /// Lists lightweight tree outline entries (omitting full content and metadata) (`A-076`).
    pub fn list_tree_outline(&self, thread_id: &str) -> BistreResult<Vec<TreeOutlineNode>> {
        let conn = self.open_reader()?;
        let mut stmt = conn
            .prepare_cached(
                "SELECT id, parent_id, role, substr(content, 1, 200), created_at_ms
                 FROM nodes WHERE thread_id = ?1 ORDER BY rowid ASC",
            )
            .map_err(map_sqlite_err)?;
        let rows = stmt
            .query_map([thread_id], |row| {
                let role_raw: String = row.get(2)?;
                Ok(TreeOutlineNode {
                    id: row.get(0)?,
                    parent_id: row.get(1)?,
                    role: NodeRole::parse(&role_raw),
                    preview: row.get(3)?,
                    created_at_ms: row.get(4)?,
                })
            })
            .map_err(map_sqlite_err)?;
        rows.collect::<Result<Vec<_>, _>>().map_err(map_sqlite_err)
    }

    /// Loads a chronological window centered on `anchor_node_id` (`before` older + anchor + `after` newer) (`A-076`).
    pub fn list_nodes_window_around(
        &self,
        thread_id: &str,
        anchor_node_id: &str,
        before: u32,
        after: u32,
    ) -> BistreResult<Vec<NodeRecord>> {
        let conn = self.open_reader()?;
        let anchor_rowid: i64 = {
            let mut stmt = conn
                .prepare_cached("SELECT rowid FROM nodes WHERE thread_id = ?1 AND id = ?2")
                .map_err(map_sqlite_err)?;
            stmt.query_row(params![thread_id, anchor_node_id], |row| row.get(0))
                .optional()
                .map_err(map_sqlite_err)?
                .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?
        };
        let before_cap = i64::from(before.min(MAX_WINDOW_SIDE));
        let after_cap = i64::from(after.min(MAX_WINDOW_SIDE));
        let mut stmt = conn
            .prepare_cached(
                "SELECT id, thread_id, parent_id, role, content, provider_meta_json, created_at_ms
                 FROM (
                     SELECT rowid, id, thread_id, parent_id, role, content, provider_meta_json, created_at_ms
                     FROM (
                         SELECT rowid, id, thread_id, parent_id, role, content, provider_meta_json, created_at_ms
                         FROM nodes WHERE thread_id = ?1 AND rowid < ?2 ORDER BY rowid DESC LIMIT ?3
                     )
                     UNION ALL
                     SELECT rowid, id, thread_id, parent_id, role, content, provider_meta_json, created_at_ms
                     FROM nodes WHERE thread_id = ?1 AND rowid = ?2
                     UNION ALL
                     SELECT rowid, id, thread_id, parent_id, role, content, provider_meta_json, created_at_ms
                     FROM (
                         SELECT rowid, id, thread_id, parent_id, role, content, provider_meta_json, created_at_ms
                         FROM nodes WHERE thread_id = ?1 AND rowid > ?2 ORDER BY rowid ASC LIMIT ?4
                     )
                 )
                 ORDER BY rowid ASC",
            )
            .map_err(map_sqlite_err)?;
        let rows = stmt
            .query_map(
                params![thread_id, anchor_rowid, before_cap, after_cap],
                map_node_row,
            )
            .map_err(map_sqlite_err)?;
        rows.collect::<Result<Vec<_>, _>>().map_err(map_sqlite_err)
    }

    /// Reads every live storage reference across `attachments`, `nodes`, `steering_queue`, and
    /// `background_tasks` inside a single consistent SQLite read snapshot (`A-125`).
    pub fn collect_live_storage_refs(&self) -> BistreResult<LiveStorageRefSnapshot> {
        let conn = self.open_reader()?;
        conn.execute_batch("BEGIN DEFERRED;")
            .map_err(map_sqlite_err)?;
        let result = collect_live_refs_in_snapshot(&conn);
        if let Err(err) = conn.execute_batch("COMMIT;") {
            tracing::warn!(error = %err, "failed to end live-refs read snapshot");
        }
        result
    }
}

fn load_pinned_ids(conn: &rusqlite::Connection, thread_id: &str) -> BistreResult<Vec<String>> {
    let key = format!("thread_pinned_nodes:{thread_id}");
    let mut stmt = conn
        .prepare_cached("SELECT value FROM kv_meta WHERE key = ?1")
        .map_err(map_sqlite_err)?;
    let raw: Option<String> = stmt
        .query_row([key], |row| row.get(0))
        .optional()
        .map_err(map_sqlite_err)?;
    let Some(json) = raw else {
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

fn collect_live_refs_in_snapshot(
    conn: &rusqlite::Connection,
) -> BistreResult<LiveStorageRefSnapshot> {
    let mut snap = LiveStorageRefSnapshot::default();
    {
        let mut stmt = conn
            .prepare_cached("SELECT storage_rel_path FROM attachments WHERE storage_rel_path != ''")
            .map_err(map_sqlite_err)?;
        let rows = stmt
            .query_map([], |row| row.get::<_, String>(0))
            .map_err(map_sqlite_err)?;
        for row in rows {
            snap.attachment_rel_paths
                .insert(row.map_err(map_sqlite_err)?);
        }
    }
    {
        let mut stmt = conn
            .prepare_cached(
                "SELECT provider_meta_json FROM nodes WHERE provider_meta_json IS NOT NULL",
            )
            .map_err(map_sqlite_err)?;
        let rows = stmt
            .query_map([], |row| row.get::<_, String>(0))
            .map_err(map_sqlite_err)?;
        for row in rows {
            snap.node_meta_jsons.push(row.map_err(map_sqlite_err)?);
        }
    }
    {
        let mut stmt = conn
            .prepare_cached(
                "SELECT attachments_json FROM steering_queue
                 WHERE status != 'cancelled' AND attachments_json != '' AND attachments_json != '[]'",
            )
            .map_err(map_sqlite_err)?;
        let rows = stmt
            .query_map([], |row| row.get::<_, String>(0))
            .map_err(map_sqlite_err)?;
        for row in rows {
            snap.steering_attachments_jsons
                .push(row.map_err(map_sqlite_err)?);
        }
    }
    {
        let mut stmt = conn
            .prepare_cached(
                "SELECT output_overflow_path FROM background_tasks
                 WHERE output_overflow_path IS NOT NULL AND output_overflow_path != ''",
            )
            .map_err(map_sqlite_err)?;
        let rows = stmt
            .query_map([], |row| row.get::<_, String>(0))
            .map_err(map_sqlite_err)?;
        for row in rows {
            snap.background_overflow_paths
                .insert(row.map_err(map_sqlite_err)?);
        }
    }
    Ok(snap)
}
