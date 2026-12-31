//! Targeted SQLite candidate projection for `list_thread_grounding`.

use std::collections::VecDeque;

use bistre_protocol::{BistreResult, NodeRecord, NodeRole};
use rusqlite::{Connection, params, params_from_iter};

use crate::StorageHandle;
use crate::durability::map_sqlite_err;
use crate::thread_repo::map_node_row;

/// Maximum rowid parameters per `IN (...)` batch, safely below SQLite's bind limit.
const MAX_STANDALONE_BATCH_ROWIDS: usize = 900;

impl StorageHandle {
    /// Nodes of `thread_id` needed for web-grounding aggregation, in `rowid ASC` order:
    /// returns empty immediately (zero `content` reads) when no grounding or web-tool metadata
    /// exists; otherwise returns grounding-bearing assistant nodes plus full turn spans (with
    /// lightweight turn boundaries) for turns containing `web_fetch`/`web_search` tool nodes.
    pub fn list_grounding_candidate_nodes(&self, thread_id: &str) -> BistreResult<Vec<NodeRecord>> {
        list_grounding_candidate_nodes_on(&*self.open_reader()?, thread_id)
    }
}

/// Metadata-only candidate scan indexed on `idx_nodes_grounding_thread_rowid` (omits `content`).
pub(crate) const GROUNDING_CANDIDATES_SQL: &str = "SELECT rowid, role FROM nodes WHERE thread_id = ?1 AND ((role = 'assistant' AND instr(provider_meta_json, '\"grounding\"') > 0) OR (role = 'tool' AND (instr(provider_meta_json, '\"web_fetch\"') > 0 OR instr(provider_meta_json, '\"web_search\"') > 0))) ORDER BY rowid ASC";

/// Nearest preceding turn boundary (`user` / `compaction_summary` / `system`), omitting `content`.
pub(crate) const GROUNDING_PREV_BOUNDARY_SQL: &str = "SELECT id, thread_id, parent_id, role, '', NULL, created_at_ms, rowid FROM nodes WHERE thread_id = ?1 AND rowid < ?2 AND role IN ('user', 'compaction_summary', 'system') ORDER BY rowid DESC LIMIT 1";

/// Nearest following turn boundary (`user` / `compaction_summary` / `system`), omitting `content`.
pub(crate) const GROUNDING_NEXT_BOUNDARY_SQL: &str = "SELECT id, thread_id, parent_id, role, '', NULL, created_at_ms, rowid FROM nodes WHERE thread_id = ?1 AND rowid > ?2 AND role IN ('user', 'compaction_summary', 'system') ORDER BY rowid ASC LIMIT 1";

/// Full turn span between two boundary rowids in `rowid ASC` order.
pub(crate) const GROUNDING_TURN_SPAN_SQL: &str = "SELECT id, thread_id, parent_id, role, content, provider_meta_json, created_at_ms FROM nodes WHERE thread_id = ?1 AND rowid > ?2 AND rowid < ?3 ORDER BY rowid ASC";

/// Builds a batched `IN (?2, ...)` SQL query for standalone grounding-bearing assistant rows.
pub(crate) fn grounding_nodes_by_rowids_sql(count: usize) -> String {
    let placeholders = (2..=count + 1)
        .map(|i| format!("?{i}"))
        .collect::<Vec<_>>()
        .join(", ");
    format!(
        "SELECT id, thread_id, parent_id, role, content, provider_meta_json, created_at_ms, rowid \
         FROM nodes WHERE thread_id = ?1 AND rowid IN ({placeholders}) ORDER BY rowid ASC"
    )
}

fn fetch_standalone_nodes_batched(
    conn: &Connection,
    thread_id: &str,
    rowids: &[i64],
) -> BistreResult<VecDeque<(i64, NodeRecord)>> {
    let mut out = VecDeque::with_capacity(rowids.len());
    for chunk in rowids.chunks(MAX_STANDALONE_BATCH_ROWIDS) {
        let sql = grounding_nodes_by_rowids_sql(chunk.len());
        let mut stmt = conn.prepare(&sql).map_err(map_sqlite_err)?;
        let mut args: Vec<&dyn rusqlite::ToSql> = Vec::with_capacity(chunk.len() + 1);
        args.push(&thread_id);
        for r in chunk {
            args.push(r);
        }
        let rows = stmt
            .query_map(params_from_iter(args), |row| {
                Ok((row.get(7)?, map_node_row(row)?))
            })
            .map_err(map_sqlite_err)?;
        for row in rows {
            out.push_back(row.map_err(map_sqlite_err)?);
        }
    }
    Ok(out)
}

fn query_boundary(
    conn: &Connection,
    sql: &str,
    thread_id: &str,
    anchor_rowid: i64,
) -> BistreResult<Option<(i64, NodeRecord)>> {
    crate::query_opt(conn, sql, params![thread_id, anchor_rowid], |row| {
        Ok((row.get(7)?, map_node_row(row)?))
    })
}

/// Returns only the nodes needed to aggregate web grounding for `thread_id` in `rowid ASC` order.
pub(crate) fn list_grounding_candidate_nodes_on(
    conn: &Connection,
    thread_id: &str,
) -> BistreResult<Vec<NodeRecord>> {
    let hits: Vec<(i64, NodeRole)> =
        crate::query_all(conn, GROUNDING_CANDIDATES_SQL, [thread_id], |row| {
            Ok((
                row.get(0)?,
                crate::query_util::parse_sql_enum(
                    1,
                    &row.get::<_, String>(1)?,
                    NodeRole::try_parse,
                    "node_role",
                )?,
            ))
        })?;
    load_grounding_candidates_from_hits_on(conn, thread_id, &hits)
}

/// Resolves full grounding candidate nodes from pre-fetched `(rowid, role)` hits in `rowid ASC` order.
pub(crate) fn load_grounding_candidates_from_hits_on(
    conn: &Connection,
    thread_id: &str,
    hits: &[(i64, NodeRole)],
) -> BistreResult<Vec<NodeRecord>> {
    if hits.is_empty() {
        return Ok(Vec::new());
    }

    let mut spans = Vec::new();
    for &(rowid, role) in hits {
        if role != NodeRole::Tool
            || spans
                .last()
                .is_some_and(|&(lo, hi, _, _)| (lo..hi).contains(&rowid))
        {
            continue;
        }
        let prev = query_boundary(conn, GROUNDING_PREV_BOUNDARY_SQL, thread_id, rowid)?;
        let next = query_boundary(conn, GROUNDING_NEXT_BOUNDARY_SQL, thread_id, rowid)?;
        let lo = prev.as_ref().map_or(i64::MIN, |(r, _)| *r);
        let hi = next.as_ref().map_or(i64::MAX, |(r, _)| *r);
        spans.push((lo, hi, prev, next));
    }

    let stand_rowids: Vec<i64> = hits
        .iter()
        .filter(|&&(r, _)| !spans.iter().any(|&(lo, hi, _, _)| (lo..hi).contains(&r)))
        .map(|&(r, _)| r)
        .collect();
    let mut stand_nodes = if stand_rowids.is_empty() {
        VecDeque::new()
    } else {
        fetch_standalone_nodes_batched(conn, thread_id, &stand_rowids)?
    };

    let mut out = Vec::with_capacity(hits.len());
    let mut last_boundary = None;
    for (lo, hi, prev, next) in spans {
        while stand_nodes.front().is_some_and(|(r, _)| (..lo).contains(r)) {
            if let Some((_, node)) = stand_nodes.pop_front() {
                out.push(node);
            }
        }
        if let Some((r, node)) = prev
            && last_boundary != Some(r)
        {
            last_boundary = Some(r);
            out.push(node);
        }
        out.extend(crate::query_all(
            conn,
            GROUNDING_TURN_SPAN_SQL,
            params![thread_id, lo, hi],
            map_node_row,
        )?);
        if let Some((r, node)) = next {
            last_boundary = Some(r);
            out.push(node);
        }
    }
    for (_, node) in stand_nodes {
        out.push(node);
    }
    Ok(out)
}
