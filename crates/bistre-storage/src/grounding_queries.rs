//! Targeted SQLite candidate projection for `list_thread_grounding`.

use bistre_protocol::{BistreResult, NodeRecord, NodeRole};
use rusqlite::{Connection, params};

use crate::StorageHandle;
use crate::thread_repo::map_node_row;

impl StorageHandle {
    /// Nodes of `thread_id` needed for web-grounding aggregation, in `rowid ASC` order:
    /// returns empty immediately (zero `content` reads) when no grounding or web-tool metadata
    /// exists; otherwise returns grounding-bearing assistant nodes plus full turn spans (with
    /// lightweight turn boundaries) for turns containing `web_fetch`/`web_search` tool nodes.
    pub fn list_grounding_candidate_nodes(&self, thread_id: &str) -> BistreResult<Vec<NodeRecord>> {
        let conn = self.open_reader()?;
        list_grounding_candidate_nodes_on(&conn, thread_id)
    }
}

/// Metadata-only candidate scan indexed on `idx_nodes_thread_rowid` (omits `content`).
pub(crate) const GROUNDING_CANDIDATES_SQL: &str = "SELECT rowid, role FROM nodes \
     WHERE thread_id = ?1 AND (\
         (role = 'assistant' AND provider_meta_json LIKE '%\"grounding\"%') \
         OR (role = 'tool' AND (provider_meta_json LIKE '%\"web_fetch\"%' OR provider_meta_json LIKE '%\"web_search\"%'))\
     ) ORDER BY rowid ASC";

/// Nearest preceding turn boundary (`user` / `compaction_summary` / `system`), omitting `content`.
pub(crate) const GROUNDING_PREV_BOUNDARY_SQL: &str = "SELECT id, thread_id, parent_id, role, '', NULL, created_at_ms, rowid \
     FROM nodes WHERE thread_id = ?1 AND rowid < ?2 \
     AND role IN ('user', 'compaction_summary', 'system') ORDER BY rowid DESC LIMIT 1";

/// Nearest following turn boundary (`user` / `compaction_summary` / `system`), omitting `content`.
pub(crate) const GROUNDING_NEXT_BOUNDARY_SQL: &str = "SELECT id, thread_id, parent_id, role, '', NULL, created_at_ms, rowid \
     FROM nodes WHERE thread_id = ?1 AND rowid > ?2 \
     AND role IN ('user', 'compaction_summary', 'system') ORDER BY rowid ASC LIMIT 1";

/// Full turn span between two boundary rowids in `rowid ASC` order.
pub(crate) const GROUNDING_TURN_SPAN_SQL: &str = "SELECT id, thread_id, parent_id, role, content, provider_meta_json, created_at_ms \
     FROM nodes WHERE thread_id = ?1 AND rowid > ?2 AND rowid < ?3 ORDER BY rowid ASC";

/// Single grounding-bearing assistant row fetched by `(thread_id, rowid)`.
pub(crate) const GROUNDING_NODE_BY_ROWID_SQL: &str = "SELECT id, thread_id, parent_id, role, content, provider_meta_json, created_at_ms \
     FROM nodes WHERE thread_id = ?1 AND rowid = ?2";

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
            let role_raw: String = row.get(1)?;
            Ok((row.get(0)?, NodeRole::parse(&role_raw)))
        })?;
    if hits.is_empty() {
        return Ok(Vec::new());
    }

    let mut spans = Vec::new();
    for &(rowid, role) in &hits {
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

    let stand: Vec<i64> = hits
        .iter()
        .filter(|&&(r, _)| !spans.iter().any(|&(lo, hi, _, _)| (lo..hi).contains(&r)))
        .map(|&(r, _)| r)
        .collect();
    let mut stand = stand.into_iter().peekable();

    let mut out = Vec::with_capacity(hits.len());
    let mut last_boundary = None;
    let push_stand = |out: &mut Vec<NodeRecord>, r: i64| -> BistreResult<()> {
        if let Some(node) = crate::query_opt(
            conn,
            GROUNDING_NODE_BY_ROWID_SQL,
            params![thread_id, r],
            map_node_row,
        )? {
            out.push(node);
        }
        Ok(())
    };
    for (lo, hi, prev, next) in spans {
        while let Some(&r) = stand.peek()
            && (..lo).contains(&r)
        {
            stand.next();
            push_stand(&mut out, r)?;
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
    for r in stand {
        push_stand(&mut out, r)?;
    }
    Ok(out)
}
