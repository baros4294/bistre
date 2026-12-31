//! Single-statement batched SQLite queries for render projection snapshots and branch unfolding.

use std::collections::{HashMap, HashSet};
use std::sync::Arc;

use bistre_protocol::{
    BistreError, BistreResult, DagNode, DiagnosticKey, NodeId, NodeKind, NodePayload, NodeRecord,
    NodeRole,
};
use rusqlite::{Row, params};

use crate::dag::{list_dag_nodes_on, map_dag_payload_row_at, opt_row_str};
use crate::durability::{err_detail, map_sqlite_err};
use crate::node_lookup::{
    RenderProjectionSnapshot, SnapshotConn, align_turn_boundary_on, filter_active_branch_folds_on,
    is_mid_turn_predecessor,
};

const MAX_NODE_WINDOW_LIMIT: usize = 10_000;
const TAG_META: i64 = 0;
const TAG_KV: i64 = 1;
const TAG_NODE: i64 = 2;

const UNFOLD_TAG_FOLD: i64 = 0;
const UNFOLD_TAG_SPAN: i64 = 1;
const UNFOLD_TAG_KV: i64 = 2;

macro_rules! render_projection_tail_sql {
    ($window_where:literal) => {
        concat!(
            " UNION ALL SELECT 1, key, value, NULL, NULL, NULL, NULL FROM kv_meta WHERE key IN (?2, ?3, ?4)",
            " UNION ALL SELECT 2, id, parent_id, role, content, provider_meta_json, created_at_ms FROM (SELECT id, parent_id, role, content, provider_meta_json, created_at_ms FROM nodes WHERE ",
            $window_where,
            " ORDER BY rowid DESC LIMIT ?5)"
        )
    };
}

pub(crate) const BATCHED_RENDER_PROJECTION_DEFAULT_SQL: &str = concat!(
    "SELECT 0 AS tag, (SELECT active_head_node_id FROM threads WHERE id = ?1), CASE WHEN EXISTS(SELECT 1 FROM nodes WHERE thread_id = ?1 AND kind = 'branch_fold') THEN 1 ELSE 0 END, NULL, NULL, NULL, NULL",
    render_projection_tail_sql!("thread_id = ?1")
);

pub(crate) const BATCHED_RENDER_PROJECTION_BEFORE_SQL: &str = concat!(
    "WITH anchor AS (SELECT rowid AS anchor_rowid FROM nodes WHERE id = ?6 AND thread_id = ?1) ",
    "SELECT 0 AS tag, (SELECT anchor_rowid FROM anchor), CASE WHEN EXISTS(SELECT 1 FROM nodes WHERE thread_id = ?1 AND kind = 'branch_fold') THEN 1 ELSE 0 END, NULL, NULL, NULL, NULL",
    render_projection_tail_sql!("thread_id = ?1 AND rowid < (SELECT anchor_rowid FROM anchor)")
);

pub(crate) const BATCHED_RENDER_PROJECTION_FROM_SQL: &str = concat!(
    "WITH anchor AS (SELECT rowid AS anchor_rowid FROM nodes WHERE id = ?6 AND thread_id = ?1) ",
    "SELECT 0 AS tag, (SELECT anchor_rowid FROM anchor), (SELECT active_head_node_id FROM threads WHERE id = ?1), CASE WHEN EXISTS(SELECT 1 FROM nodes WHERE thread_id = ?1 AND rowid < (SELECT anchor_rowid FROM anchor)) THEN 1 ELSE 0 END, CASE WHEN EXISTS(SELECT 1 FROM nodes WHERE thread_id = ?1 AND kind = 'branch_fold') THEN 1 ELSE 0 END, NULL, NULL",
    render_projection_tail_sql!("thread_id = ?1 AND rowid >= (SELECT anchor_rowid FROM anchor)")
);

pub(crate) const UNFOLD_BRANCH_SNAPSHOT_SQL: &str = "WITH RECURSIVE fold_row AS (SELECT id, parent_id, kind, role, content, provider_meta_json, payload_json, created_at_ms FROM nodes WHERE ?3 IS NOT NULL AND thread_id = ?1 AND id = ?3), stop_node(id) AS (SELECT CASE WHEN parent_id IS NOT NULL AND parent_id != ?2 THEN parent_id ELSE NULL END FROM fold_row), reachable(id) AS (SELECT id FROM nodes WHERE thread_id = ?1 AND id = ?2 AND ((SELECT id FROM stop_node) IS NULL OR id != (SELECT id FROM stop_node)) UNION SELECT CASE WHEN leg.k = 0 THEN e.parent_id ELSE substr(n.payload_json, instr(n.payload_json, '\"folded_branch_head\":\"') + 22, 64) END FROM reachable r CROSS JOIN (SELECT 0 AS k UNION ALL SELECT 1 AS k) leg LEFT JOIN dag_edges e ON leg.k = 0 AND e.thread_id = ?1 AND e.child_id = r.id AND ((SELECT id FROM stop_node) IS NULL OR e.parent_id != (SELECT id FROM stop_node)) LEFT JOIN nodes n ON leg.k = 1 AND n.thread_id = ?1 AND n.id = r.id AND n.kind = 'branch_fold' WHERE (leg.k = 0 AND e.parent_id IS NOT NULL) OR (leg.k = 1 AND instr(n.payload_json, '\"folded_branch_head\":\"') > 0 AND ((SELECT id FROM stop_node) IS NULL OR substr(n.payload_json, instr(n.payload_json, '\"folded_branch_head\":\"') + 22, 64) != (SELECT id FROM stop_node))) LIMIT ?4 + 1) SELECT 0 AS tag, f.id, f.parent_id, f.kind, f.role, f.content, f.provider_meta_json, f.payload_json, f.created_at_ms, (SELECT group_concat(e.parent_id, ',' ORDER BY e.ord ASC) FROM dag_edges e WHERE e.thread_id = ?1 AND e.child_id = f.id AND e.ord > 0) FROM fold_row f UNION ALL SELECT 1 AS tag, n.id, n.parent_id, n.kind, n.role, n.content, n.provider_meta_json, n.payload_json, n.created_at_ms, (SELECT group_concat(e.parent_id, ',' ORDER BY e.ord ASC) FROM dag_edges e WHERE e.thread_id = ?1 AND e.child_id = n.id AND e.ord > 0) FROM reachable r CROSS JOIN nodes n ON n.thread_id = ?1 AND n.id = r.id UNION ALL SELECT 2 AS tag, key, value, NULL, NULL, NULL, NULL, NULL, NULL, NULL FROM kv_meta WHERE key IN (?5, ?6, ?7)";

/// Consistent single-snapshot payload returned by [`crate::StorageHandle::load_unfold_branch_snapshot`].
#[derive(Debug, Clone)]
pub struct UnfoldBranchSnapshot {
    pub unfolded_nodes: Vec<DagNode>,
    pub excluded_json: Option<String>,
    pub pinned_context_node_id: Option<String>,
    pub pinned_reply_ids_json: Option<String>,
}

struct KvTriple {
    excluded_key: String,
    context_pin_key: String,
    pinned_nodes_key: String,
    excluded_json: Option<String>,
    pinned_context_node_id: Option<String>,
    pinned_reply_ids_json: Option<String>,
}

impl KvTriple {
    fn new(thread_id: &str) -> Self {
        Self {
            excluded_key: format!("thread_excluded:{thread_id}"),
            context_pin_key: format!("thread_context_start:{thread_id}"),
            pinned_nodes_key: format!("thread_pinned_nodes:{thread_id}"),
            excluded_json: None,
            pinned_context_node_id: None,
            pinned_reply_ids_json: None,
        }
    }

    fn apply(&mut self, row: &Row<'_>) -> BistreResult<()> {
        let key = row
            .get_ref(1)
            .and_then(|v| v.as_str().map_err(rusqlite::Error::from))
            .map_err(map_sqlite_err)?;
        let val: String = row.get(2).map_err(map_sqlite_err)?;
        if key == self.excluded_key {
            self.excluded_json = Some(val);
        } else if key == self.context_pin_key {
            self.pinned_context_node_id = Some(val);
        } else if key == self.pinned_nodes_key {
            self.pinned_reply_ids_json = Some(val);
        }
        Ok(())
    }
}

fn map_tagged_node(row: &Row<'_>, thread_id: &str) -> BistreResult<NodeRecord> {
    let role_raw = row
        .get_ref(3)
        .and_then(|v| v.as_str().map_err(rusqlite::Error::from))
        .map_err(map_sqlite_err)?;
    let role = crate::query_util::parse_sql_enum(3, role_raw, NodeRole::try_parse, "node_role")
        .map_err(map_sqlite_err)?;
    Ok(NodeRecord {
        id: row.get(1).map_err(map_sqlite_err)?,
        thread_id: thread_id.to_owned(),
        parent_id: row.get(2).map_err(map_sqlite_err)?,
        role,
        content: row.get(4).map_err(map_sqlite_err)?,
        provider_meta_json: row.get(5).map_err(map_sqlite_err)?,
        created_at_ms: row.get(6).map_err(map_sqlite_err)?,
    })
}

fn map_tagged_dag_node(row: &Row<'_>, thread_id: &Arc<str>) -> BistreResult<DagNode> {
    let mut node = map_dag_payload_row_at(row, 1, thread_id)?;
    if let Some(extra_csv) = opt_row_str(row, 9)? {
        for raw in extra_csv.split(',') {
            node.parents.push(NodeId::parse(raw)?);
        }
    }
    Ok(node)
}

#[derive(Clone, Copy)]
enum RenderQueryMode {
    Default,
    Before,
    From,
}

struct BatchedRenderRaw {
    anchor_rowid: Option<i64>,
    active_head: Option<String>,
    earlier_before_anchor: bool,
    has_branch_folds: bool,
    nodes: Vec<NodeRecord>,
    kv: KvTriple,
}

fn run_batched_render_query(
    snap: SnapshotConn<'_>,
    thread_id: &str,
    mode: RenderQueryMode,
    anchor: Option<&str>,
    cap: usize,
) -> BistreResult<BatchedRenderRaw> {
    let sql = match mode {
        RenderQueryMode::Default => BATCHED_RENDER_PROJECTION_DEFAULT_SQL,
        RenderQueryMode::Before => BATCHED_RENDER_PROJECTION_BEFORE_SQL,
        RenderQueryMode::From => BATCHED_RENDER_PROJECTION_FROM_SQL,
    };
    let probe = i64::try_from(cap.saturating_add(1)).unwrap_or(10_001);
    let mut raw = BatchedRenderRaw {
        anchor_rowid: None,
        active_head: None,
        earlier_before_anchor: false,
        has_branch_folds: false,
        nodes: Vec::with_capacity(cap.min(512).saturating_add(1)),
        kv: KvTriple::new(thread_id),
    };
    #[cfg(test)]
    crate::query_util::record_sql_for_test(sql);
    let mut stmt = snap.prepare_cached(sql).map_err(map_sqlite_err)?;
    let mut rows = if let Some(anchor_id) = anchor {
        stmt.query(params![
            thread_id,
            &raw.kv.excluded_key,
            &raw.kv.context_pin_key,
            &raw.kv.pinned_nodes_key,
            probe,
            anchor_id,
        ])
    } else {
        stmt.query(params![
            thread_id,
            &raw.kv.excluded_key,
            &raw.kv.context_pin_key,
            &raw.kv.pinned_nodes_key,
            probe,
        ])
    }
    .map_err(map_sqlite_err)?;
    while let Some(row) = rows.next().map_err(map_sqlite_err)? {
        match row.get::<_, i64>(0).map_err(map_sqlite_err)? {
            TAG_META => match mode {
                RenderQueryMode::Default => {
                    raw.active_head = row.get(1).map_err(map_sqlite_err)?;
                    raw.has_branch_folds = row.get::<_, i64>(2).map_err(map_sqlite_err)? != 0;
                }
                RenderQueryMode::Before => {
                    raw.anchor_rowid = row.get(1).map_err(map_sqlite_err)?;
                    raw.has_branch_folds = row.get::<_, i64>(2).map_err(map_sqlite_err)? != 0;
                }
                RenderQueryMode::From => {
                    raw.anchor_rowid = row.get(1).map_err(map_sqlite_err)?;
                    raw.active_head = row.get(2).map_err(map_sqlite_err)?;
                    raw.earlier_before_anchor =
                        row.get::<_, Option<i64>>(3).map_err(map_sqlite_err)? == Some(1);
                    raw.has_branch_folds = row.get::<_, i64>(4).map_err(map_sqlite_err)? != 0;
                }
            },
            TAG_KV => raw.kv.apply(row)?,
            TAG_NODE => raw.nodes.push(map_tagged_node(row, thread_id)?),
            _ => {
                return Err(err_detail(
                    DiagnosticKey::InternalError,
                    crate::STORAGE_DETAIL_CORRUPT,
                ));
            }
        }
    }
    Ok(raw)
}

fn load_before_or_default_raw(
    snap: SnapshotConn<'_>,
    thread_id: &str,
    before_node_id: Option<&str>,
    cap: usize,
) -> BistreResult<BatchedRenderRaw> {
    if let Some(before_id) = before_node_id {
        let raw = run_batched_render_query(
            snap,
            thread_id,
            RenderQueryMode::Before,
            Some(before_id),
            cap,
        )?;
        if raw.anchor_rowid.is_none() {
            return Err(err_detail(DiagnosticKey::StorageNotFound, "window_anchor"));
        }
        Ok(raw)
    } else {
        run_batched_render_query(snap, thread_id, RenderQueryMode::Default, None, cap)
    }
}

pub(crate) fn load_render_projection_snapshot_batched_on(
    snap: SnapshotConn<'_>,
    thread_id: &str,
    before_node_id: Option<&str>,
    from_node_id: Option<&str>,
    limit: usize,
) -> BistreResult<RenderProjectionSnapshot> {
    let cap = limit.clamp(1, MAX_NODE_WINDOW_LIMIT);
    let mut raw = if let Some(anchor) = from_node_id {
        let candidate =
            run_batched_render_query(snap, thread_id, RenderQueryMode::From, Some(anchor), cap)?;
        if candidate.anchor_rowid.is_some() {
            candidate
        } else {
            load_before_or_default_raw(snap, thread_id, before_node_id, cap)?
        }
    } else {
        load_before_or_default_raw(snap, thread_id, before_node_id, cap)?
    };

    let truncated = raw.nodes.len() > cap;
    // When `truncated`, `raw.nodes[cap]` (in DESC order) is the immediate predecessor of the
    // oldest retained node. If it is not a mid-turn predecessor, backward turn alignment is a
    // guaranteed no-op and we skip the lookbehind SQL round-trip completely.
    let skip_turn_align = truncated
        && raw
            .nodes
            .get(cap)
            .is_some_and(|pred| !is_mid_turn_predecessor(pred));
    if truncated {
        raw.nodes.truncate(cap);
    }
    raw.nodes.reverse();
    let mut has_earlier = truncated || raw.earlier_before_anchor;
    if !skip_turn_align {
        align_turn_boundary_on(&snap, thread_id, &mut raw.nodes, &mut has_earlier)?;
    }
    let branch_folds = if raw.has_branch_folds {
        let all_folds = list_dag_nodes_on(snap, thread_id, Some(NodeKind::BranchFold))?;
        let db_head = before_node_id
            .is_none()
            .then_some(raw.active_head)
            .flatten();
        filter_active_branch_folds_on(snap, thread_id, &raw.nodes, all_folds, db_head.as_deref())?
    } else {
        Vec::new()
    };
    Ok(RenderProjectionSnapshot {
        nodes: raw.nodes,
        has_earlier,
        branch_folds,
        excluded_json: raw.kv.excluded_json,
        pinned_context_node_id: raw.kv.pinned_context_node_id,
        pinned_reply_ids_json: raw.kv.pinned_reply_ids_json,
    })
}

fn replay_unfolded_span(
    nodes_by_id: &HashMap<NodeId, DagNode>,
    head: &NodeId,
    stop_at: Option<&NodeId>,
) -> BistreResult<Vec<DagNode>> {
    let max_nodes = usize::try_from(crate::MAX_BRANCH_DEPTH).unwrap_or(usize::MAX);
    let mut out_ids: Vec<NodeId> = Vec::new();
    let mut visited: HashSet<NodeId> = HashSet::new();
    let mut stack: Vec<(NodeId, Option<NodeId>)> = vec![(*head, stop_at.copied())];
    while let Some((mut cursor, cur_stop)) = stack.pop() {
        while Some(cursor) != cur_stop {
            if out_ids.len() >= max_nodes {
                return Err(err_detail(
                    DiagnosticKey::InvalidInput,
                    "dag_traversal_limit",
                ));
            }
            if !visited.insert(cursor) {
                return Err(err_detail(
                    DiagnosticKey::InvalidInput,
                    "dag_cycle_detected",
                ));
            }
            let node = nodes_by_id
                .get(&cursor)
                .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
            if let NodePayload::BranchFold {
                folded_branch_head, ..
            } = node.payload.as_ref()
            {
                let fold_stop = node
                    .parents
                    .first()
                    .filter(|p| *p != folded_branch_head)
                    .copied();
                if let Some(anc) = fold_stop
                    && Some(anc) != cur_stop
                {
                    stack.push((anc, cur_stop));
                }
                stack.push((*folded_branch_head, fold_stop.or(cur_stop)));
                break;
            }
            out_ids.push(cursor);
            match node.parents.first() {
                Some(&parent) => cursor = parent,
                None => break,
            }
        }
    }
    out_ids.reverse();
    let mut out = Vec::with_capacity(out_ids.len());
    for id in out_ids {
        if let Some(node) = nodes_by_id.get(&id) {
            out.push(node.clone());
        }
    }
    Ok(out)
}

pub(crate) fn load_unfold_branch_snapshot_on(
    snap: SnapshotConn<'_>,
    thread_id: &str,
    head_id: &NodeId,
    fold_node_id: Option<&NodeId>,
) -> BistreResult<UnfoldBranchSnapshot> {
    let head_hex = head_id.to_hex();
    let fold_hex = fold_node_id.map(NodeId::to_hex);
    let mut kv = KvTriple::new(thread_id);
    let shared_tid: Arc<str> = Arc::from(thread_id);
    let mut fold_node: Option<DagNode> = None;
    let mut span_nodes: HashMap<NodeId, DagNode> = HashMap::new();
    let mut span_count = 0_usize;

    #[cfg(test)]
    crate::query_util::record_sql_for_test(UNFOLD_BRANCH_SNAPSHOT_SQL);
    let mut stmt = snap
        .prepare_cached(UNFOLD_BRANCH_SNAPSHOT_SQL)
        .map_err(map_sqlite_err)?;
    let mut rows = stmt
        .query(params![
            thread_id,
            head_hex.as_str(),
            fold_hex
                .as_ref()
                .map(bistre_protocol::dag::NodeIdHex::as_str),
            crate::MAX_BRANCH_DEPTH,
            &kv.excluded_key,
            &kv.context_pin_key,
            &kv.pinned_nodes_key,
        ])
        .map_err(map_sqlite_err)?;
    while let Some(row) = rows.next().map_err(map_sqlite_err)? {
        match row.get::<_, i64>(0).map_err(map_sqlite_err)? {
            UNFOLD_TAG_FOLD => fold_node = Some(map_tagged_dag_node(row, &shared_tid)?),
            UNFOLD_TAG_SPAN => {
                span_count += 1;
                let node = map_tagged_dag_node(row, &shared_tid)?;
                span_nodes.insert(node.id, node);
            }
            UNFOLD_TAG_KV => kv.apply(row)?,
            _ => {
                return Err(err_detail(
                    DiagnosticKey::InternalError,
                    crate::STORAGE_DETAIL_CORRUPT,
                ));
            }
        }
    }

    let stop_at = if fold_node_id.is_some() {
        let fold = fold_node.ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
        match fold.payload.as_ref() {
            NodePayload::BranchFold {
                folded_branch_head, ..
            } if folded_branch_head == head_id => {
                fold.parents.first().filter(|p| *p != head_id).copied()
            }
            _ => {
                return Err(BistreError::with_detail(
                    DiagnosticKey::InvalidInput,
                    "fold_node_mismatch",
                ));
            }
        }
    } else {
        None
    };

    if i64::try_from(span_count).unwrap_or(i64::MAX) > crate::MAX_BRANCH_DEPTH {
        return Err(err_detail(
            DiagnosticKey::InvalidInput,
            "dag_traversal_limit",
        ));
    }
    let unfolded_nodes = replay_unfolded_span(&span_nodes, head_id, stop_at.as_ref())?;
    Ok(UnfoldBranchSnapshot {
        unfolded_nodes,
        excluded_json: kv.excluded_json,
        pinned_context_node_id: kv.pinned_context_node_id,
        pinned_reply_ids_json: kv.pinned_reply_ids_json,
    })
}
