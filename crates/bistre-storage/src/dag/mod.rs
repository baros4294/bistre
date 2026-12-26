//! SQLite persistence and query facade for the unified Content-Addressed Node DAG (`Schema v1`).
//!
//! All conversational and structured DAG nodes live in the single canonical `nodes` table,
//! linked by `dag_edges` and lightweight named head pointers in `dag_refs`. Batch edge loading
//! eliminates N+1 queries on `load_thread_dag` and `list_dag_nodes`.

pub(crate) mod mutations;

use std::collections::{HashMap, HashSet};

use bistre_protocol::dag::compute_node_id_and_json;
use bistre_protocol::{
    BistreError, BistreResult, DagNode, DagRef, DiagnosticKey, InMemoryDag, NodeId, NodeKind,
    NodePayload, NodeRole,
};
use rusqlite::{Connection, Transaction, params};

use crate::durability::{err_detail, query_exists};
use crate::node_lookup::{SnapshotConn, with_deferred_snapshot};
use crate::thread_repo::exec_cached;
use crate::{StorageHandle, now_unix_ms, query_all, query_opt};

fn node_exists_on(conn: &Connection, thread_id: &str, id: &str) -> BistreResult<bool> {
    let sql = "SELECT 1 FROM nodes WHERE thread_id = ?1 AND id = ?2";
    Ok(query_opt(conn, sql, params![thread_id, id], |_| Ok(()))?.is_some())
}

fn extract_node_columns(payload: &NodePayload) -> (&'static str, &str, Option<&str>) {
    match payload {
        NodePayload::Message {
            role,
            content,
            provider_meta_json,
            ..
        } => (
            role.as_str(),
            content.as_str(),
            provider_meta_json.as_deref(),
        ),
        NodePayload::BranchFold { summary, .. } => ("system", summary.as_str(), None),
        NodePayload::ToolCall { output_json, .. } => ("tool", output_json.as_str(), None),
        NodePayload::Plan { title, .. } => ("system", title.as_str(), None),
        NodePayload::Diff { file_path, .. } => ("system", file_path.as_str(), None),
        NodePayload::Artifact { filename, .. } => ("system", filename.as_str(), None),
        NodePayload::SessionMeta { value, .. } => ("system", value.as_str(), None),
    }
}

const INSERT_NODE_SQL: &str = "INSERT INTO nodes (id, thread_id, parent_id, kind, role, content, provider_meta_json, payload_json, created_at_ms) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)";
const INSERT_DAG_EDGE_SQL: &str =
    "INSERT INTO dag_edges (thread_id, child_id, parent_id, ord) VALUES (?1, ?2, ?3, ?4)";

pub(crate) fn insert_dag_node_in_tx(tx: &Transaction<'_>, node: &DagNode) -> BistreResult<bool> {
    let (expected_id, payload_json) =
        compute_node_id_and_json(&node.thread_id, node.kind, &node.parents, &node.payload)?;
    if expected_id != node.id {
        return Err(err_detail(
            DiagnosticKey::InvalidInput,
            "dag_node_id_mismatch",
        ));
    }
    let id_hex = node.id.to_hex();
    if node_exists_on(tx, &node.thread_id, id_hex.as_str())? {
        return Ok(false);
    }
    if node.parents.len() > 1 {
        let mut seen = HashSet::with_capacity(node.parents.len());
        for parent in &node.parents {
            if parent == &node.id || !seen.insert(parent) {
                return Err(err_detail(
                    DiagnosticKey::InvalidInput,
                    "dag_invalid_parent",
                ));
            }
        }
    } else if node.parents.first() == Some(&node.id) {
        return Err(err_detail(
            DiagnosticKey::InvalidInput,
            "dag_invalid_parent",
        ));
    }
    for parent in &node.parents {
        let p_hex = parent.to_hex();
        if !node_exists_on(tx, &node.thread_id, p_hex.as_str())? {
            let exists_sql = "SELECT EXISTS(SELECT 1 FROM nodes WHERE id = ?1)";
            let other = query_exists(tx, exists_sql, p_hex.as_str())?;
            return Err(if other {
                BistreError::new(DiagnosticKey::StorageParentThreadMismatch)
            } else {
                err_detail(DiagnosticKey::StorageNotFound, "dag_parent_missing")
            });
        }
    }
    let primary_parent = node.parents.first().map(NodeId::to_hex);
    let (role, content, provider_meta_json) = extract_node_columns(&node.payload);
    exec_cached(
        tx,
        INSERT_NODE_SQL,
        params![
            id_hex.as_str(),
            &node.thread_id,
            primary_parent.as_deref(),
            node.kind.as_str(),
            role,
            content,
            provider_meta_json,
            payload_json,
            node.created_at_ms
        ],
    )?;
    if !content.is_empty() {
        crate::search::sync_node_cjk_insert(tx, tx.last_insert_rowid(), content)?;
    }
    for (idx, parent) in node.parents.iter().enumerate() {
        let ord = i64::try_from(idx).unwrap_or(i64::MAX);
        exec_cached(
            tx,
            INSERT_DAG_EDGE_SQL,
            params![
                &node.thread_id,
                id_hex.as_str(),
                parent.to_hex().as_str(),
                ord
            ],
        )?;
    }
    Ok(true)
}

const NODE_BATCH_CHUNK: usize = 64;
const CJK_BATCH_CHUNK: usize = 128;

fn build_multi_values_sql(prefix: &str, cols: usize, rows: usize, suffix: &str) -> String {
    let mut sql = String::with_capacity(prefix.len() + rows * (cols * 2 + 2) + suffix.len());
    sql.push_str(prefix);
    for r in 0..rows {
        if r > 0 {
            sql.push(',');
        }
        sql.push('(');
        for c in 0..cols {
            if c > 0 {
                sql.push(',');
            }
            sql.push('?');
        }
        sql.push(')');
    }
    sql.push_str(suffix);
    sql
}

fn insert_nodes_chunk(
    tx: &Transaction<'_>,
    chunk: &[(DagNode, String)],
    collect_rowids: bool,
    rowids_out: &mut Vec<i64>,
) -> BistreResult<()> {
    let sql = build_multi_values_sql(
        "INSERT INTO nodes (id, thread_id, parent_id, kind, role, content, provider_meta_json, payload_json, created_at_ms) VALUES ",
        9,
        chunk.len(),
        "",
    );
    let mut stmt = tx
        .prepare_cached(&sql)
        .map_err(crate::durability::map_sqlite_err)?;
    let mut idx = 1_usize;
    for (node, payload_json) in chunk {
        let id_hex = node.id.to_hex();
        let primary_parent = node.parents.first().map(NodeId::to_hex);
        let (role, content, provider_meta_json) = extract_node_columns(&node.payload);
        stmt.raw_bind_parameter(idx, id_hex.as_str())
            .map_err(crate::durability::map_sqlite_err)?;
        stmt.raw_bind_parameter(idx + 1, node.thread_id.as_str())
            .map_err(crate::durability::map_sqlite_err)?;
        stmt.raw_bind_parameter(idx + 2, primary_parent.as_deref())
            .map_err(crate::durability::map_sqlite_err)?;
        stmt.raw_bind_parameter(idx + 3, node.kind.as_str())
            .map_err(crate::durability::map_sqlite_err)?;
        stmt.raw_bind_parameter(idx + 4, role)
            .map_err(crate::durability::map_sqlite_err)?;
        stmt.raw_bind_parameter(idx + 5, content)
            .map_err(crate::durability::map_sqlite_err)?;
        stmt.raw_bind_parameter(idx + 6, provider_meta_json)
            .map_err(crate::durability::map_sqlite_err)?;
        stmt.raw_bind_parameter(idx + 7, payload_json.as_str())
            .map_err(crate::durability::map_sqlite_err)?;
        stmt.raw_bind_parameter(idx + 8, node.created_at_ms)
            .map_err(crate::durability::map_sqlite_err)?;
        idx += 9;
    }
    stmt.raw_execute()
        .map_err(crate::durability::map_sqlite_err)?;
    if collect_rowids && !chunk.is_empty() {
        let last_rowid = tx.last_insert_rowid();
        let count = i64::try_from(chunk.len()).unwrap_or(0);
        let first_rowid = last_rowid - count + 1;
        rowids_out.extend(first_rowid..=last_rowid);
    }
    Ok(())
}

fn insert_cjk_chunk(tx: &Transaction<'_>, chunk: &[(i64, String)]) -> BistreResult<()> {
    let sql = build_multi_values_sql(
        "INSERT INTO nodes_fts_cjk (rowid, content) VALUES ",
        2,
        chunk.len(),
        "",
    );
    let mut stmt = tx
        .prepare_cached(&sql)
        .map_err(crate::durability::map_sqlite_err)?;
    let mut idx = 1_usize;
    for (rowid, tokens) in chunk {
        stmt.raw_bind_parameter(idx, *rowid)
            .map_err(crate::durability::map_sqlite_err)?;
        stmt.raw_bind_parameter(idx + 1, tokens.as_str())
            .map_err(crate::durability::map_sqlite_err)?;
        idx += 2;
    }
    stmt.raw_execute()
        .map_err(crate::durability::map_sqlite_err)?;
    Ok(())
}

/// Inserts a topologically ordered batch of freshly constructed `(DagNode, payload_json)` pairs
/// into a brand-new thread inside `tx`, using phase-separated multi-row inserts so FTS5 flushes
/// once per batch instead of once per node.
pub(crate) fn insert_verified_dag_nodes_batch_in_tx(
    tx: &Transaction<'_>,
    nodes: &[(DagNode, String)],
) -> BistreResult<()> {
    if nodes.is_empty() {
        return Ok(());
    }
    let cjk_active = crate::search::cjk_index_active(tx)?;
    let mut rowids = if cjk_active {
        Vec::with_capacity(nodes.len())
    } else {
        Vec::new()
    };
    for chunk in nodes.chunks(NODE_BATCH_CHUNK) {
        insert_nodes_chunk(tx, chunk, cjk_active, &mut rowids)?;
    }

    {
        let mut edge_stmt = tx
            .prepare_cached(INSERT_DAG_EDGE_SQL)
            .map_err(crate::durability::map_sqlite_err)?;
        for (node, _) in nodes {
            if node.parents.is_empty() {
                continue;
            }
            let child_hex = node.id.to_hex();
            for (idx, &parent) in node.parents.iter().enumerate() {
                let ord = i64::try_from(idx).unwrap_or(i64::MAX);
                let parent_hex = parent.to_hex();
                edge_stmt
                    .execute(params![
                        node.thread_id.as_str(),
                        child_hex.as_str(),
                        parent_hex.as_str(),
                        ord
                    ])
                    .map_err(crate::durability::map_sqlite_err)?;
            }
        }
    }

    if cjk_active {
        let mut cjk_rows: Vec<(i64, String)> = Vec::new();
        for ((node, _), rowid) in nodes.iter().zip(rowids) {
            let (_, content, _) = extract_node_columns(&node.payload);
            if !content.is_empty() {
                let tokens = crate::search::extract_cjk_tokens(content);
                if !tokens.is_empty() {
                    cjk_rows.push((rowid, tokens));
                }
            }
        }
        for chunk in cjk_rows.chunks(CJK_BATCH_CHUNK) {
            insert_cjk_chunk(tx, chunk)?;
        }
    }
    Ok(())
}

pub(crate) fn upsert_dag_ref_in_tx(tx: &Transaction<'_>, dag_ref: &DagRef) -> BistreResult<()> {
    let name = dag_ref.ref_name.trim();
    if name.is_empty() {
        return Err(err_detail(
            DiagnosticKey::InvalidInput,
            "empty_dag_ref_name",
        ));
    }
    let sql = "INSERT INTO dag_refs (thread_id, ref_name, head_node_id, updated_at_ms) VALUES (?1, ?2, ?3, ?4) ON CONFLICT(thread_id, ref_name) DO UPDATE SET head_node_id = excluded.head_node_id, updated_at_ms = excluded.updated_at_ms";
    exec_cached(
        tx,
        sql,
        params![
            &dag_ref.thread_id,
            name,
            dag_ref.head_node_id.to_hex().as_str(),
            dag_ref.updated_at_ms
        ],
    )?;
    Ok(())
}

type RawNodeRow = (
    String,
    String,
    String,
    String,
    String,
    Option<String>,
    Option<String>,
    i64,
);
type RawRefRow = (String, String, String, i64);

pub(super) fn map_raw_node_row(r: &rusqlite::Row<'_>) -> rusqlite::Result<RawNodeRow> {
    Ok((
        r.get(0)?,
        r.get(1)?,
        r.get(2)?,
        r.get(3)?,
        r.get(4)?,
        r.get(5)?,
        r.get(6)?,
        r.get(7)?,
    ))
}

fn map_dag_ref_row(r: &rusqlite::Row<'_>) -> rusqlite::Result<RawRefRow> {
    Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?))
}

fn decode_dag_ref((thread_id, ref_name, head, updated_at_ms): RawRefRow) -> BistreResult<DagRef> {
    let head_node_id = NodeId::parse(&head)?;
    Ok(DagRef {
        thread_id,
        ref_name,
        head_node_id,
        updated_at_ms,
    })
}

pub(super) const SELECT_DAG_NODE: &str = "SELECT thread_id, id, kind, role, content, provider_meta_json, payload_json, created_at_ms FROM nodes";
const SELECT_DAG_REF: &str =
    "SELECT thread_id, ref_name, head_node_id, updated_at_ms FROM dag_refs";

fn row_str<'a>(r: &'a rusqlite::Row<'_>, idx: usize) -> BistreResult<&'a str> {
    r.get_ref(idx)
        .and_then(|v| Ok(v.as_str()?))
        .map_err(crate::durability::map_sqlite_err)
}

fn load_secondary_edges_by_id(
    snap: SnapshotConn<'_>,
    thread_id: &str,
) -> BistreResult<HashMap<NodeId, Vec<NodeId>>> {
    let sql = "SELECT child_id, parent_id FROM dag_edges WHERE thread_id = ?1 AND ord > 0 ORDER BY child_id, ord ASC";
    let mut stmt = snap
        .prepare_cached(sql)
        .map_err(crate::durability::map_sqlite_err)?;
    let mut rows = stmt
        .query([thread_id])
        .map_err(crate::durability::map_sqlite_err)?;
    let mut map: HashMap<NodeId, Vec<NodeId>> = HashMap::new();
    while let Some(r) = rows.next().map_err(crate::durability::map_sqlite_err)? {
        let child_id = NodeId::parse(row_str(r, 0)?)?;
        let parent_id = NodeId::parse(row_str(r, 1)?)?;
        map.entry(child_id).or_default().push(parent_id);
    }
    Ok(map)
}

fn try_fast_decode_message_payload(
    r: &rusqlite::Row<'_>,
    payload_json: &str,
) -> BistreResult<Option<NodePayload>> {
    // Canonical key order: content, kind, legacy_node_id, provider_meta_json, role, sub_run_id.
    if !payload_json.starts_with("{\"content\":\"") {
        return Ok(None);
    }
    let Some(without_brace) = payload_json.strip_suffix('}') else {
        return Ok(None);
    };
    let role_str = row_str(r, 3)?;
    let Some(before_role_quote) = without_brace.strip_suffix('"') else {
        return Ok(None);
    };
    let Some(before_role_val) = before_role_quote.strip_suffix(role_str) else {
        return Ok(None);
    };
    let Some(before_role) = before_role_val.strip_suffix(",\"role\":\"") else {
        return Ok(None);
    };
    let provider_meta_json: Option<String> = r.get(5).map_err(crate::durability::map_sqlite_err)?;
    if provider_meta_json.is_some() {
        return Ok(None);
    }
    let legacy_node_id = if before_role.ends_with(",\"kind\":\"message\"") {
        None
    } else if let Some(before_id_quote) = before_role.strip_suffix('"')
        && let Some((_, inner)) =
            before_id_quote.rsplit_once(",\"kind\":\"message\",\"legacy_node_id\":\"")
    {
        if inner.contains('\\') || inner.contains('"') {
            return Ok(None);
        }
        Some(inner.to_owned())
    } else {
        return Ok(None);
    };
    let content = row_str(r, 4)?.to_owned();
    Ok(Some(NodePayload::Message {
        role: NodeRole::parse(role_str),
        content,
        provider_meta_json,
        sub_run_id: None,
        legacy_node_id,
    }))
}

fn map_dag_payload_row(r: &rusqlite::Row<'_>, thread_id: &str) -> BistreResult<DagNode> {
    let id = NodeId::parse(row_str(r, 0)?)?;
    let primary_parent = match r.get_ref(1).map_err(crate::durability::map_sqlite_err)? {
        rusqlite::types::ValueRef::Text(bytes) => {
            let s = std::str::from_utf8(bytes).map_err(|_| {
                err_detail(DiagnosticKey::InternalError, crate::STORAGE_DETAIL_CORRUPT)
            })?;
            Some(NodeId::parse(s)?)
        }
        rusqlite::types::ValueRef::Null => None,
        _ => {
            return Err(err_detail(
                DiagnosticKey::InternalError,
                crate::STORAGE_DETAIL_CORRUPT,
            ));
        }
    };
    let kind = NodeKind::parse(row_str(r, 2)?);
    let payload_json = row_str(r, 6)?;
    let payload = if kind == NodeKind::Message
        && let Some(fast) = try_fast_decode_message_payload(r, payload_json)?
    {
        fast
    } else {
        serde_json::from_str::<NodePayload>(payload_json)
            .map_err(|_| err_detail(DiagnosticKey::InternalError, crate::STORAGE_DETAIL_CORRUPT))?
    };
    let created_at_ms: i64 = r.get(7).map_err(crate::durability::map_sqlite_err)?;
    let mut parents = Vec::with_capacity(usize::from(primary_parent.is_some()));
    if let Some(p) = primary_parent {
        parents.push(p);
    }
    Ok(DagNode {
        id,
        thread_id: thread_id.to_owned(),
        parents,
        kind,
        payload,
        created_at_ms,
    })
}

pub(super) fn load_thread_edges_map(
    snap: SnapshotConn<'_>,
    thread_id: &str,
) -> BistreResult<HashMap<String, Vec<NodeId>>> {
    let sql =
        "SELECT child_id, parent_id FROM dag_edges WHERE thread_id = ?1 ORDER BY child_id, ord ASC";
    let rows = query_all(&snap, sql, [thread_id], |r| {
        Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?))
    })?;
    let mut map: HashMap<String, Vec<NodeId>> = HashMap::new();
    for (child_id, parent_raw) in rows {
        map.entry(child_id)
            .or_default()
            .push(NodeId::parse(&parent_raw)?);
    }
    Ok(map)
}

pub(super) fn decode_dag_node_with_parents(
    row: RawNodeRow,
    parents: Vec<NodeId>,
) -> BistreResult<DagNode> {
    let (
        thread_id,
        id_raw,
        kind_raw,
        role_raw,
        content,
        provider_meta_json,
        payload_json,
        created_at_ms,
    ) = row;
    let id = NodeId::parse(&id_raw)?;
    let payload = match payload_json {
        Some(json) => serde_json::from_str::<NodePayload>(&json)
            .map_err(|_| err_detail(DiagnosticKey::InternalError, crate::STORAGE_DETAIL_CORRUPT))?,
        None => NodePayload::Message {
            role: NodeRole::parse(&role_raw),
            content,
            provider_meta_json,
            sub_run_id: None,
            legacy_node_id: Some(id_raw),
        },
    };
    let kind = NodeKind::parse(&kind_raw);
    Ok(DagNode {
        id,
        thread_id,
        parents,
        kind,
        payload,
        created_at_ms,
    })
}

pub(super) fn list_dag_refs_on(conn: &Connection, thread_id: &str) -> BistreResult<Vec<DagRef>> {
    let sql = format!("{SELECT_DAG_REF} WHERE thread_id = ?1 ORDER BY ref_name ASC");
    query_all(conn, &sql, [thread_id], map_dag_ref_row)?
        .into_iter()
        .map(decode_dag_ref)
        .collect()
}

pub(crate) const WALK_DAG_BRANCH_SQL: &str = "WITH RECURSIVE branch(id, depth) AS ( SELECT id, 0 FROM nodes WHERE thread_id = ?1 AND id = ?2 AND payload_json IS NOT NULL UNION ALL SELECT e.parent_id, b.depth + 1 FROM branch b CROSS JOIN dag_edges e ON e.thread_id = ?1 AND e.child_id = b.id AND e.ord = 0 CROSS JOIN nodes n ON n.thread_id = ?1 AND n.id = e.parent_id AND n.payload_json IS NOT NULL WHERE b.depth < ?3 ) SELECT n.thread_id, n.id, n.kind, n.role, n.content, n.provider_meta_json, n.payload_json, n.created_at_ms FROM branch b CROSS JOIN nodes n ON n.thread_id = ?1 AND n.id = b.id ORDER BY b.depth DESC";

const WALK_DAG_BRANCH_EDGES_SQL: &str = "WITH RECURSIVE branch(id, depth) AS ( SELECT id, 0 FROM nodes WHERE thread_id = ?1 AND id = ?2 AND payload_json IS NOT NULL UNION ALL SELECT e.parent_id, b.depth + 1 FROM branch b CROSS JOIN dag_edges e ON e.thread_id = ?1 AND e.child_id = b.id AND e.ord = 0 WHERE b.depth < ?3 ) SELECT e.child_id, e.parent_id FROM branch b CROSS JOIN dag_edges e ON e.thread_id = ?1 AND e.child_id = b.id ORDER BY e.child_id, e.ord ASC";

pub(crate) const LIST_DAG_NODES_SQL: &str = "SELECT id, parent_id, kind, role, content, provider_meta_json, payload_json, created_at_ms FROM nodes WHERE thread_id = ?1 AND payload_json IS NOT NULL ORDER BY created_at_ms ASC, rowid ASC";
pub(crate) const LIST_DAG_NODES_BY_KIND_SQL: &str = "SELECT id, parent_id, kind, role, content, provider_meta_json, payload_json, created_at_ms FROM nodes WHERE thread_id = ?1 AND kind = ?2 AND payload_json IS NOT NULL ORDER BY created_at_ms ASC, rowid ASC";

pub(crate) fn list_dag_nodes_on(
    snap: SnapshotConn<'_>,
    thread_id: &str,
    kind: Option<NodeKind>,
) -> BistreResult<Vec<DagNode>> {
    let sql = if kind.is_some() {
        LIST_DAG_NODES_BY_KIND_SQL
    } else {
        LIST_DAG_NODES_SQL
    };
    let mut stmt = snap
        .prepare_cached(sql)
        .map_err(crate::durability::map_sqlite_err)?;
    let mut rows = if let Some(k) = kind {
        stmt.query(params![thread_id, k.as_str()])
    } else {
        stmt.query([thread_id])
    }
    .map_err(crate::durability::map_sqlite_err)?;
    let mut out = Vec::new();
    while let Some(r) = rows.next().map_err(crate::durability::map_sqlite_err)? {
        out.push(map_dag_payload_row(r, thread_id)?);
    }
    if out.is_empty() {
        return Ok(out);
    }
    let mut extra_edges = load_secondary_edges_by_id(snap, thread_id)?;
    if !extra_edges.is_empty() {
        for node in &mut out {
            if let Some(more) = extra_edges.remove(&node.id) {
                node.parents.extend(more);
            }
        }
    }
    Ok(out)
}

fn walk_dag_branch_on(
    snap: SnapshotConn<'_>,
    thread_id: &str,
    head_id: &NodeId,
) -> BistreResult<Vec<DagNode>> {
    let probe_depth = crate::MAX_BRANCH_DEPTH;
    let head_hex = head_id.to_hex();
    let rows = query_all(
        &snap,
        WALK_DAG_BRANCH_SQL,
        params![thread_id, head_hex.as_str(), probe_depth],
        map_raw_node_row,
    )?;
    if rows.is_empty() {
        return Err(BistreError::new(DiagnosticKey::StorageNotFound));
    }
    if i64::try_from(rows.len()).unwrap_or(i64::MAX) > probe_depth {
        return Err(err_detail(
            DiagnosticKey::InvalidInput,
            "dag_traversal_limit",
        ));
    }
    let edge_rows = query_all(
        &snap,
        WALK_DAG_BRANCH_EDGES_SQL,
        params![thread_id, head_hex.as_str(), probe_depth],
        |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)),
    )?;
    let mut edges: HashMap<String, Vec<NodeId>> = HashMap::with_capacity(rows.len());
    for (child_id, parent_raw) in edge_rows {
        edges
            .entry(child_id)
            .or_default()
            .push(NodeId::parse(&parent_raw)?);
    }
    let mut seen = HashSet::with_capacity(rows.len());
    let mut out = Vec::with_capacity(rows.len());
    for row in rows {
        if !seen.insert(row.1.clone()) {
            return Err(err_detail(
                DiagnosticKey::InvalidInput,
                "dag_cycle_detected",
            ));
        }
        let parents = edges.remove(&row.1).unwrap_or_default();
        out.push(decode_dag_node_with_parents(row, parents)?);
    }
    Ok(out)
}

/// Typed `BistreError::detail_code` returned when `persist_branch_fold` observes that
/// `threads.active_head_node_id` no longer matches the caller's `expected_head_id`.
pub const STORAGE_DETAIL_HEAD_CONFLICT: &str = "branch_fold_head_conflict";

impl StorageHandle {
    /// Persists a content-addressed [`DagNode`] and its parent edges atomically.
    pub fn put_dag_node(&self, node: DagNode) -> BistreResult<DagNode> {
        self.write_node_change_tx(move |tx| {
            insert_dag_node_in_tx(tx, &node)?;
            Ok(node.clone())
        })
    }

    /// Fetches a single [`DagNode`] by `(thread_id, id)`.
    pub fn get_dag_node(&self, thread_id: &str, id: &NodeId) -> BistreResult<Option<DagNode>> {
        with_deferred_snapshot(self, "get_dag_node", |snap| {
            let sql = format!("{SELECT_DAG_NODE} WHERE thread_id = ?1 AND id = ?2");
            let id_hex = id.to_hex();
            let Some(row) = query_opt(
                &snap,
                &sql,
                params![thread_id, id_hex.as_str()],
                map_raw_node_row,
            )?
            else {
                return Ok(None);
            };
            let edge_sql = "SELECT parent_id FROM dag_edges WHERE thread_id = ?1 AND child_id = ?2 ORDER BY ord ASC";
            let parents = query_all(&snap, edge_sql, params![thread_id, id_hex.as_str()], |r| {
                r.get::<_, String>(0)
            })?
            .into_iter()
            .map(|s| NodeId::parse(&s))
            .collect::<BistreResult<Vec<_>>>()?;
            Ok(Some(decode_dag_node_with_parents(row, parents)?))
        })
    }

    /// Lists DAG nodes for `thread_id`, optionally filtered by [`NodeKind`], oldest first.
    /// Batch-loads all edges in a single query to avoid N+1 round-trips.
    pub fn list_dag_nodes(
        &self,
        thread_id: &str,
        kind: Option<NodeKind>,
    ) -> BistreResult<Vec<DagNode>> {
        with_deferred_snapshot(self, "list_dag_nodes", |snap| {
            list_dag_nodes_on(snap, thread_id, kind)
        })
    }

    /// Walks primary-parent links from `head_id` back to root, returning root-to-head order.
    pub fn walk_dag_branch(&self, thread_id: &str, head_id: &NodeId) -> BistreResult<Vec<DagNode>> {
        with_deferred_snapshot(self, "walk_dag_branch", |snap| {
            walk_dag_branch_on(snap, thread_id, head_id)
        })
    }

    /// Atomically updates or creates a lightweight named head reference in `dag_refs`.
    pub fn set_dag_ref(
        &self,
        thread_id: String,
        ref_name: String,
        head_node_id: NodeId,
    ) -> BistreResult<DagRef> {
        let dag_ref = DagRef {
            thread_id,
            ref_name,
            head_node_id,
            updated_at_ms: now_unix_ms(),
        };
        self.write_tx(move |tx| {
            upsert_dag_ref_in_tx(tx, &dag_ref)?;
            Ok(dag_ref)
        })
    }

    /// Looks up a named head reference for `thread_id`.
    pub fn get_dag_ref(&self, thread_id: &str, ref_name: &str) -> BistreResult<Option<DagRef>> {
        let sql = format!("{SELECT_DAG_REF} WHERE thread_id = ?1 AND ref_name = ?2");
        query_opt(
            &*self.open_reader()?,
            &sql,
            params![thread_id, ref_name],
            map_dag_ref_row,
        )?
        .map(decode_dag_ref)
        .transpose()
    }

    /// Lists all named head references belonging to `thread_id`.
    pub fn list_dag_refs(&self, thread_id: &str) -> BistreResult<Vec<DagRef>> {
        list_dag_refs_on(&*self.open_reader()?, thread_id)
    }

    /// Atomically verifies `threads.active_head_node_id == expected_head_id`, persists a
    /// `BranchFold` node and re-anchored tail nodes, remaps side-table/`kv_meta` rows for
    /// `tail_id_map`, advances `dag_refs` `main` and `threads.active_head_node_id`, and verifies
    /// remapped rows resolve on the committed head's lineage.
    pub fn persist_branch_fold(
        &self,
        expected_head_id: &NodeId,
        fold_node: &DagNode,
        reanchored_tail: &[DagNode],
        tail_id_map: &[(NodeId, NodeId)],
    ) -> BistreResult<NodeId> {
        let (expected_head, fold, tail, remap) = (
            *expected_head_id,
            fold_node.clone(),
            reanchored_tail.to_vec(),
            tail_id_map.to_vec(),
        );
        self.write_node_change_tx(move |tx| {
            let current_head: Option<Option<String>> = query_opt(
                tx,
                "SELECT active_head_node_id FROM threads WHERE id = ?1",
                [&fold.thread_id],
                |row| row.get(0),
            )?;
            let Some(current_head) = current_head else {
                return Err(BistreError::new(DiagnosticKey::StorageNotFound));
            };
            let expected_hex = expected_head.to_hex();
            if current_head.as_deref() != Some(expected_hex.as_str()) {
                return Err(err_detail(
                    DiagnosticKey::InvalidInput,
                    STORAGE_DETAIL_HEAD_CONFLICT,
                ));
            }
            for node in std::iter::once(&fold).chain(&tail) {
                insert_dag_node_in_tx(tx, node)?;
            }
            let head_id = tail.last().unwrap_or(&fold).id;
            let head_hex = head_id.to_hex();
            mutations::remap_fold_tail_side_tables_in_tx(tx, &fold.thread_id, &remap)?;
            upsert_dag_ref_in_tx(
                tx,
                &DagRef {
                    thread_id: fold.thread_id.clone(),
                    ref_name: "main".to_owned(),
                    head_node_id: head_id,
                    updated_at_ms: fold.created_at_ms,
                },
            )?;
            if exec_cached(
                tx,
                "UPDATE threads SET active_head_node_id = ?1, updated_at_ms = ?2 WHERE id = ?3 AND active_head_node_id = ?4",
                params![
                    head_hex.as_str(),
                    fold.created_at_ms,
                    &fold.thread_id,
                    expected_hex.as_str()
                ],
            )? == 0
            {
                return Err(err_detail(
                    DiagnosticKey::InvalidInput,
                    STORAGE_DETAIL_HEAD_CONFLICT,
                ));
            }
            mutations::verify_fold_remap_lineage_in_tx(
                tx,
                &fold.thread_id,
                head_hex.as_str(),
                &remap,
            )?;
            Ok(head_id)
        })
    }

    /// Loads all DAG nodes and refs for `thread_id` into an [`InMemoryDag`] in insertion order,
    /// using a single batched edge query instead of per-node edge lookups.
    pub fn load_thread_dag(&self, thread_id: &str) -> BistreResult<InMemoryDag> {
        with_deferred_snapshot(self, "load_thread_dag", |snap| {
            const SQL: &str = "SELECT id, parent_id, kind, role, content, provider_meta_json, payload_json, created_at_ms FROM nodes WHERE thread_id = ?1 AND payload_json IS NOT NULL ORDER BY rowid ASC";
            let mut stmt = snap
                .prepare_cached(SQL)
                .map_err(crate::durability::map_sqlite_err)?;
            let mut rows = stmt
                .query([thread_id])
                .map_err(crate::durability::map_sqlite_err)?;
            let mut decoded = Vec::new();
            while let Some(r) = rows.next().map_err(crate::durability::map_sqlite_err)? {
                decoded.push(map_dag_payload_row(r, thread_id)?);
            }
            let mut extra_edges = if decoded.is_empty() {
                HashMap::new()
            } else {
                load_secondary_edges_by_id(snap, thread_id)?
            };
            let mut dag = InMemoryDag::new();
            for mut node in decoded {
                if let Some(more) = extra_edges.remove(&node.id) {
                    node.parents.extend(more);
                }
                dag.insert(node)?;
            }
            for r in list_dag_refs_on(&snap, thread_id)? {
                dag.set_ref(r.thread_id, &r.ref_name, r.head_node_id, r.updated_at_ms)?;
            }
            Ok(dag)
        })
    }

    /// Deletes a named head reference in `dag_refs` without modifying immutable DAG nodes.
    pub fn delete_dag_ref(&self, thread_id: &str, ref_name: &str) -> BistreResult<()> {
        let (tid, name) = (thread_id.to_owned(), ref_name.trim().to_owned());
        self.write_tx(move |tx| {
            let sql = "DELETE FROM dag_refs WHERE thread_id = ?1 AND ref_name = ?2";
            exec_cached(tx, sql, params![&tid, &name]).map(|_| ())
        })
    }
}
