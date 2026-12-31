//! SQLite row mapping, fast-path payload decoding, batch edge loading, listing, and branch
//! walking helpers for the Content-Addressed Node DAG.

use std::collections::{HashMap, HashSet};
use std::sync::Arc;

use bistre_protocol::{
    BistreError, BistreResult, DagNode, DagRef, DiagnosticKey, InMemoryDag, NodeId, NodeKind,
    NodeParents, NodePayload, NodeRole,
};
use rusqlite::{Connection, params};

use crate::durability::{err_detail, map_sqlite_err};
use crate::node_lookup::SnapshotConn;
use crate::{query_all, query_opt};

pub(super) type RawNodeRow = (String, String, String, String, i64);
type RawRefRow = (String, String, String, i64);

pub(super) fn map_raw_node_row(r: &rusqlite::Row<'_>) -> rusqlite::Result<RawNodeRow> {
    Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?))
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

macro_rules! select_dag_node_sql {
    ($suffix:literal) => {
        concat!(
            "SELECT thread_id, id, kind, payload_json, created_at_ms FROM nodes",
            $suffix
        )
    };
}
pub(super) use select_dag_node_sql;

macro_rules! select_dag_ref_sql {
    ($suffix:literal) => {
        concat!(
            "SELECT thread_id, ref_name, head_node_id, updated_at_ms FROM dag_refs",
            $suffix
        )
    };
}

const GET_DAG_NODE_SQL: &str = select_dag_node_sql!(" WHERE thread_id = ?1 AND id = ?2");
const GET_DAG_REF_SQL: &str = select_dag_ref_sql!(" WHERE thread_id = ?1 AND ref_name = ?2");
const LIST_DAG_REFS_SQL: &str = select_dag_ref_sql!(" WHERE thread_id = ?1 ORDER BY ref_name ASC");

fn row_str<'a>(r: &'a rusqlite::Row<'_>, idx: usize) -> BistreResult<&'a str> {
    r.get_ref(idx)
        .and_then(|v| Ok(v.as_str()?))
        .map_err(map_sqlite_err)
}

fn load_secondary_edges_by_id(
    snap: SnapshotConn<'_>,
    thread_id: &str,
) -> BistreResult<HashMap<NodeId, Vec<NodeId>>> {
    let sql = "SELECT child_id, parent_id FROM dag_edges WHERE thread_id = ?1 AND ord > 0 ORDER BY child_id, ord ASC";
    let mut stmt = snap.prepare_cached(sql).map_err(map_sqlite_err)?;
    let mut rows = stmt.query([thread_id]).map_err(map_sqlite_err)?;
    let mut map: HashMap<NodeId, Vec<NodeId>> = HashMap::new();
    while let Some(r) = rows.next().map_err(map_sqlite_err)? {
        let child_id = NodeId::parse(row_str(r, 0)?)?;
        let parent_id = NodeId::parse(row_str(r, 1)?)?;
        map.entry(child_id).or_default().push(parent_id);
    }
    Ok(map)
}

fn opt_row_str<'a>(r: &'a rusqlite::Row<'_>, idx: usize) -> BistreResult<Option<&'a str>> {
    let corrupt = || err_detail(DiagnosticKey::InternalError, crate::STORAGE_DETAIL_CORRUPT);
    match r.get_ref(idx).map_err(map_sqlite_err)? {
        rusqlite::types::ValueRef::Null => Ok(None),
        rusqlite::types::ValueRef::Text(b) => {
            std::str::from_utf8(b).map(Some).map_err(|_| corrupt())
        }
        _ => Err(corrupt()),
    }
}

fn strip_canonical_json_str_suffix<'a>(haystack: &'a str, raw: &str) -> Option<&'a str> {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let bytes = haystack.strip_suffix('"')?.as_bytes();
    let mut pos = bytes.len();
    for &b in raw.as_bytes().iter().rev() {
        match b {
            b'"' | b'\\' | b'\x08' | b'\x0c' | b'\n' | b'\r' | b'\t' => {
                let esc = match b {
                    b'"' => b'"',
                    b'\\' => b'\\',
                    b'\x08' => b'b',
                    b'\x0c' => b'f',
                    b'\n' => b'n',
                    b'\r' => b'r',
                    _ => b't',
                };
                if pos < 2 || bytes.get(pos - 2..pos) != Some(&[b'\\', esc][..]) {
                    return None;
                }
                pos -= 2;
            }
            0x00..=0x1f => {
                let hi = *HEX.get(usize::from(b >> 4))?;
                let lo = *HEX.get(usize::from(b & 0x0f))?;
                if pos < 6
                    || bytes.get(pos - 6..pos) != Some(&[b'\\', b'u', b'0', b'0', hi, lo][..])
                {
                    return None;
                }
                pos -= 6;
            }
            _ => {
                if pos < 1 || bytes.get(pos - 1) != Some(&b) {
                    return None;
                }
                pos -= 1;
            }
        }
    }
    if pos < 1 || bytes.get(pos - 1) != Some(&b'"') {
        return None;
    }
    haystack.get(..pos - 1)
}

pub(crate) fn try_fast_decode_message_payload(
    role_str: &str,
    content: &str,
    provider_meta_json: Option<&str>,
    payload_json: &str,
) -> Option<NodePayload> {
    // Canonical key order: content, kind, legacy_node_id, provider_meta_json, role, sub_run_id.
    if !payload_json.starts_with("{\"content\":\"") {
        return None;
    }
    let role = NodeRole::try_parse(role_str)?;
    if role.as_str() != role_str {
        return None;
    }
    let before_role = payload_json
        .strip_suffix('}')?
        .strip_suffix('"')?
        .strip_suffix(role_str)?
        .strip_suffix(",\"role\":\"")?;
    let before_meta = match provider_meta_json {
        Some(meta) => strip_canonical_json_str_suffix(before_role, meta)?
            .strip_suffix(",\"provider_meta_json\":")?,
        None => before_role,
    };
    let (before_kind, legacy_node_id) =
        if let Some(prefix) = before_meta.strip_suffix(",\"kind\":\"message\"") {
            (prefix, None)
        } else if let Some(before_id_quote) = before_meta.strip_suffix('"')
            && let Some((prefix, inner)) =
                before_id_quote.rsplit_once(",\"kind\":\"message\",\"legacy_node_id\":\"")
        {
            if inner.contains('\\') || inner.contains('"') {
                return None;
            }
            (prefix, Some(inner.to_owned()))
        } else {
            return None;
        };
    if strip_canonical_json_str_suffix(before_kind, content) != Some("{\"content\":") {
        return None;
    }
    Some(NodePayload::Message {
        role,
        content: content.to_owned(),
        provider_meta_json: provider_meta_json.map(str::to_owned),
        sub_run_id: None,
        legacy_node_id,
    })
}

fn map_dag_payload_row(r: &rusqlite::Row<'_>, thread_id: &Arc<str>) -> BistreResult<DagNode> {
    let id = NodeId::parse(row_str(r, 0)?)?;
    let primary_parent = match r.get_ref(1).map_err(map_sqlite_err)? {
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
        && let Some(fast) = try_fast_decode_message_payload(
            row_str(r, 3)?,
            row_str(r, 4)?,
            opt_row_str(r, 5)?,
            payload_json,
        ) {
        fast
    } else {
        serde_json::from_str::<NodePayload>(payload_json)
            .map_err(|_| err_detail(DiagnosticKey::InternalError, crate::STORAGE_DETAIL_CORRUPT))?
    };
    let created_at_ms: i64 = r.get(7).map_err(map_sqlite_err)?;
    let parents = primary_parent.map_or_else(NodeParents::empty, NodeParents::one);
    Ok(DagNode {
        id,
        thread_id: Arc::clone(thread_id),
        parents,
        kind,
        payload: Arc::new(payload),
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
    let (thread_id, id_raw, kind_raw, payload_json, created_at_ms) = row;
    let id = NodeId::parse(&id_raw)?;
    let payload = serde_json::from_str::<NodePayload>(&payload_json)
        .map_err(|_| err_detail(DiagnosticKey::InternalError, crate::STORAGE_DETAIL_CORRUPT))?;
    let kind = NodeKind::parse(&kind_raw);
    Ok(DagNode {
        id,
        thread_id: Arc::from(thread_id),
        parents: NodeParents::from(parents),
        kind,
        payload: Arc::new(payload),
        created_at_ms,
    })
}

pub(super) fn get_dag_node_on(
    snap: SnapshotConn<'_>,
    thread_id: &str,
    id: &NodeId,
) -> BistreResult<Option<DagNode>> {
    let id_hex = id.to_hex();
    let Some(row) = query_opt(
        &snap,
        GET_DAG_NODE_SQL,
        params![thread_id, id_hex.as_str()],
        map_raw_node_row,
    )?
    else {
        return Ok(None);
    };
    let edge_sql =
        "SELECT parent_id FROM dag_edges WHERE thread_id = ?1 AND child_id = ?2 ORDER BY ord ASC";
    let parents = query_all(&snap, edge_sql, params![thread_id, id_hex.as_str()], |r| {
        r.get::<_, String>(0)
    })?
    .into_iter()
    .map(|s| NodeId::parse(&s))
    .collect::<BistreResult<Vec<_>>>()?;
    Ok(Some(decode_dag_node_with_parents(row, parents)?))
}

pub(super) fn get_dag_ref_on(
    conn: &Connection,
    thread_id: &str,
    ref_name: &str,
) -> BistreResult<Option<DagRef>> {
    query_opt(
        conn,
        GET_DAG_REF_SQL,
        params![thread_id, ref_name],
        map_dag_ref_row,
    )?
    .map(decode_dag_ref)
    .transpose()
}

pub(super) fn list_dag_refs_on(conn: &Connection, thread_id: &str) -> BistreResult<Vec<DagRef>> {
    query_all(conn, LIST_DAG_REFS_SQL, [thread_id], map_dag_ref_row)?
        .into_iter()
        .map(decode_dag_ref)
        .collect()
}

pub(crate) const WALK_DAG_BRANCH_SQL: &str = "WITH RECURSIVE branch(id, depth) AS ( SELECT id, 0 FROM nodes WHERE thread_id = ?1 AND id = ?2 UNION ALL SELECT e.parent_id, b.depth + 1 FROM branch b CROSS JOIN dag_edges e ON e.thread_id = ?1 AND e.child_id = b.id AND e.ord = 0 CROSS JOIN nodes n ON n.thread_id = ?1 AND n.id = e.parent_id WHERE b.depth < ?3 ) SELECT n.thread_id, n.id, n.kind, n.payload_json, n.created_at_ms FROM branch b CROSS JOIN nodes n ON n.thread_id = ?1 AND n.id = b.id ORDER BY b.depth DESC";

pub(crate) const LOAD_REACHABLE_DAG_SUBGRAPH_SQL: &str = "WITH RECURSIVE reachable(id) AS ( SELECT id FROM nodes WHERE thread_id = ?1 AND id = ?2 UNION SELECT CASE WHEN leg.k = 0 THEN e.parent_id ELSE substr(n.payload_json, instr(n.payload_json, '\"folded_branch_head\":\"') + 22, 64) END FROM reachable r CROSS JOIN (SELECT 0 AS k UNION ALL SELECT 1 AS k) leg LEFT JOIN dag_edges e ON leg.k = 0 AND e.thread_id = ?1 AND e.child_id = r.id LEFT JOIN nodes n ON leg.k = 1 AND n.thread_id = ?1 AND n.id = r.id AND n.kind = 'branch_fold' WHERE (leg.k = 0 AND e.parent_id IS NOT NULL) OR (leg.k = 1 AND instr(n.payload_json, '\"folded_branch_head\":\"') > 0) LIMIT ?3 + 1 ) SELECT n.id, n.parent_id, n.kind, n.role, n.content, n.provider_meta_json, n.payload_json, n.created_at_ms, (SELECT group_concat(e.parent_id, ',' ORDER BY e.ord ASC) FROM dag_edges e WHERE e.thread_id = ?1 AND e.child_id = n.id AND e.ord > 0) FROM reachable r CROSS JOIN nodes n ON n.thread_id = ?1 AND n.id = r.id ORDER BY n.created_at_ms ASC, n.rowid ASC";

const WALK_DAG_BRANCH_EDGES_SQL: &str = "WITH RECURSIVE branch(id, depth) AS ( SELECT id, 0 FROM nodes WHERE thread_id = ?1 AND id = ?2 UNION ALL SELECT e.parent_id, b.depth + 1 FROM branch b CROSS JOIN dag_edges e ON e.thread_id = ?1 AND e.child_id = b.id AND e.ord = 0 WHERE b.depth < ?3 ) SELECT e.child_id, e.parent_id FROM branch b CROSS JOIN dag_edges e ON e.thread_id = ?1 AND e.child_id = b.id ORDER BY e.child_id, e.ord ASC";

pub(crate) const LIST_DAG_NODES_SQL: &str = "SELECT id, parent_id, kind, role, content, provider_meta_json, payload_json, created_at_ms FROM nodes WHERE thread_id = ?1 ORDER BY created_at_ms ASC, rowid ASC";
pub(crate) const LIST_DAG_NODES_BY_KIND_SQL: &str = "SELECT id, parent_id, kind, role, content, provider_meta_json, payload_json, created_at_ms FROM nodes WHERE thread_id = ?1 AND kind = ?2 ORDER BY created_at_ms ASC, rowid ASC";

pub(crate) fn load_reachable_dag_subgraph_on(
    snap: SnapshotConn<'_>,
    thread_id: &str,
    leaf_id: &NodeId,
) -> BistreResult<Vec<DagNode>> {
    let leaf_hex = leaf_id.to_hex();
    let mut stmt = snap
        .prepare_cached(LOAD_REACHABLE_DAG_SUBGRAPH_SQL)
        .map_err(map_sqlite_err)?;
    let mut rows = stmt
        .query(params![
            thread_id,
            leaf_hex.as_str(),
            crate::MAX_BRANCH_DEPTH
        ])
        .map_err(map_sqlite_err)?;
    let shared_thread_id: Arc<str> = Arc::from(thread_id);
    let mut out = Vec::new();
    while let Some(r) = rows.next().map_err(map_sqlite_err)? {
        let mut node = map_dag_payload_row(r, &shared_thread_id)?;
        if let Some(extra_csv) = opt_row_str(r, 8)? {
            for raw in extra_csv.split(',') {
                node.parents.push(NodeId::parse(raw)?);
            }
        }
        out.push(node);
    }
    if out.is_empty() {
        return Err(crate::durability::not_found());
    }
    if i64::try_from(out.len()).unwrap_or(i64::MAX) > crate::MAX_BRANCH_DEPTH {
        return Err(err_detail(
            DiagnosticKey::InvalidInput,
            "dag_traversal_limit",
        ));
    }
    Ok(out)
}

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
    let mut stmt = snap.prepare_cached(sql).map_err(map_sqlite_err)?;
    let mut rows = if let Some(k) = kind {
        stmt.query(params![thread_id, k.as_str()])
    } else {
        stmt.query([thread_id])
    }
    .map_err(map_sqlite_err)?;
    let shared_thread_id: Arc<str> = Arc::from(thread_id);
    let mut out = Vec::new();
    while let Some(r) = rows.next().map_err(map_sqlite_err)? {
        out.push(map_dag_payload_row(r, &shared_thread_id)?);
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

pub(super) fn walk_dag_branch_on(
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

pub(super) fn load_thread_dag_on(
    snap: SnapshotConn<'_>,
    thread_id: &str,
) -> BistreResult<InMemoryDag> {
    const SQL: &str = "SELECT id, parent_id, kind, role, content, provider_meta_json, payload_json, created_at_ms FROM nodes WHERE thread_id = ?1 ORDER BY rowid ASC";
    let mut stmt = snap.prepare_cached(SQL).map_err(map_sqlite_err)?;
    let mut rows = stmt.query([thread_id]).map_err(map_sqlite_err)?;
    let shared_thread_id: Arc<str> = Arc::from(thread_id);
    let mut decoded = Vec::new();
    while let Some(r) = rows.next().map_err(map_sqlite_err)? {
        decoded.push(map_dag_payload_row(r, &shared_thread_id)?);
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
}
