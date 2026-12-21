//! Targeted SQLite candidate projection for `list_thread_grounding`.

use bistre_protocol::{BistreResult, NodeRecord, NodeRole};
use rusqlite::{Connection, OptionalExtension, params};

use crate::durability::map_sqlite_err;
use crate::thread_repo::map_node_row;

/// Metadata-only candidate scan indexed on `idx_nodes_thread_rowid` (omits `content`).
pub(crate) const GROUNDING_CANDIDATES_SQL: &str = "SELECT rowid, role FROM nodes \
     WHERE thread_id = ?1 AND (\
         (role = 'assistant' AND provider_meta_json LIKE '%\"grounding\"%') \
         OR (role = 'tool' AND (provider_meta_json LIKE '%\"web_fetch\"%' OR provider_meta_json LIKE '%\"web_search\"%'))\
     ) ORDER BY rowid ASC";

/// Nearest preceding turn boundary (`user` / `compaction_summary` / `system`), omitting `content`.
pub(crate) const GROUNDING_PREV_BOUNDARY_SQL: &str = "SELECT rowid, id, parent_id, role, created_at_ms \
     FROM nodes WHERE thread_id = ?1 AND rowid < ?2 \
     AND role IN ('user', 'compaction_summary', 'system') ORDER BY rowid DESC LIMIT 1";

/// Nearest following turn boundary (`user` / `compaction_summary` / `system`), omitting `content`.
pub(crate) const GROUNDING_NEXT_BOUNDARY_SQL: &str = "SELECT rowid, id, parent_id, role, created_at_ms \
     FROM nodes WHERE thread_id = ?1 AND rowid > ?2 \
     AND role IN ('user', 'compaction_summary', 'system') ORDER BY rowid ASC LIMIT 1";

/// Full turn span between two boundary rowids in `rowid ASC` order.
pub(crate) const GROUNDING_TURN_SPAN_SQL: &str = "SELECT id, thread_id, parent_id, role, content, provider_meta_json, created_at_ms \
     FROM nodes WHERE thread_id = ?1 AND rowid > ?2 AND rowid < ?3 ORDER BY rowid ASC";

/// Single grounding-bearing assistant row fetched by `(thread_id, rowid)`.
pub(crate) const GROUNDING_NODE_BY_ROWID_SQL: &str = "SELECT id, thread_id, parent_id, role, content, provider_meta_json, created_at_ms \
     FROM nodes WHERE thread_id = ?1 AND rowid = ?2";

struct ToolTurnSpan {
    start_exclusive: i64,
    end_exclusive: i64,
    prev_boundary: Option<(i64, NodeRecord)>,
    next_boundary: Option<(i64, NodeRecord)>,
}

fn query_boundary(
    conn: &Connection,
    sql: &str,
    thread_id: &str,
    anchor_rowid: i64,
) -> BistreResult<Option<(i64, NodeRecord)>> {
    let mut stmt = conn.prepare_cached(sql).map_err(map_sqlite_err)?;
    stmt.query_row(params![thread_id, anchor_rowid], |row| {
        let role_raw: String = row.get(3)?;
        Ok((
            row.get(0)?,
            NodeRecord {
                id: row.get(1)?,
                thread_id: thread_id.to_owned(),
                parent_id: row.get(2)?,
                role: NodeRole::parse(&role_raw),
                content: String::new(),
                provider_meta_json: None,
                created_at_ms: row.get(4)?,
            },
        ))
    })
    .optional()
    .map_err(map_sqlite_err)
}

fn push_node_by_rowid(
    conn: &Connection,
    thread_id: &str,
    rowid: i64,
    out: &mut Vec<NodeRecord>,
    last_rowid: &mut Option<i64>,
) -> BistreResult<()> {
    let mut stmt = conn
        .prepare_cached(GROUNDING_NODE_BY_ROWID_SQL)
        .map_err(map_sqlite_err)?;
    if let Some(node) = stmt
        .query_row(params![thread_id, rowid], map_node_row)
        .optional()
        .map_err(map_sqlite_err)?
    {
        out.push(node);
        *last_rowid = Some(rowid);
    }
    Ok(())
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

    let mut spans: Vec<ToolTurnSpan> = Vec::new();
    for &(rowid, role) in &hits {
        if role != NodeRole::Tool
            || spans
                .last()
                .is_some_and(|s| rowid > s.start_exclusive && rowid < s.end_exclusive)
        {
            continue;
        }
        let prev_boundary = query_boundary(conn, GROUNDING_PREV_BOUNDARY_SQL, thread_id, rowid)?;
        let next_boundary = query_boundary(conn, GROUNDING_NEXT_BOUNDARY_SQL, thread_id, rowid)?;
        let start_exclusive = prev_boundary.as_ref().map_or(i64::MIN, |(r, _)| *r);
        let end_exclusive = next_boundary.as_ref().map_or(i64::MAX, |(r, _)| *r);
        spans.push(ToolTurnSpan {
            start_exclusive,
            end_exclusive,
            prev_boundary,
            next_boundary,
        });
    }

    let mut standalone = Vec::new();
    let mut span_idx = 0_usize;
    for &(rowid, role) in &hits {
        if role != NodeRole::Assistant {
            continue;
        }
        while spans
            .get(span_idx)
            .is_some_and(|s| s.end_exclusive <= rowid)
        {
            span_idx += 1;
        }
        if !spans
            .get(span_idx)
            .is_some_and(|s| rowid > s.start_exclusive && rowid < s.end_exclusive)
        {
            standalone.push(rowid);
        }
    }

    let mut out = Vec::with_capacity(standalone.len() + spans.len() * 4);
    let mut last_rowid: Option<i64> = None;
    let mut stand_iter = standalone.into_iter().peekable();
    for span in spans {
        while let Some(&rowid) = stand_iter.peek()
            && rowid < span.start_exclusive
        {
            stand_iter.next();
            push_node_by_rowid(conn, thread_id, rowid, &mut out, &mut last_rowid)?;
        }
        if let Some((r, node)) = span.prev_boundary
            && last_rowid != Some(r)
        {
            last_rowid = Some(r);
            out.push(node);
        }
        out.extend(crate::query_all(
            conn,
            GROUNDING_TURN_SPAN_SQL,
            params![thread_id, span.start_exclusive, span.end_exclusive],
            map_node_row,
        )?);
        if let Some((r, node)) = span.next_boundary {
            last_rowid = Some(r);
            out.push(node);
        }
    }
    for rowid in stand_iter {
        push_node_by_rowid(conn, thread_id, rowid, &mut out, &mut last_rowid)?;
    }
    Ok(out)
}
