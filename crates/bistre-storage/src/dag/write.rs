//! Single-node and multi-values batch SQLite write helpers for the Content-Addressed Node DAG.

use std::collections::HashSet;

use bistre_protocol::dag::compute_node_id_json;
use bistre_protocol::{
    BistreError, BistreResult, DagNode, DagRef, DiagnosticKey, NodeId, NodePayload,
};
use rusqlite::{Connection, Transaction, params};

use crate::durability::{err_detail, query_exists};
use crate::query_opt;
use crate::thread_repo::exec_cached;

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

pub(crate) fn insert_dag_node_in_tx(
    tx: &Transaction<'_>,
    node: &DagNode,
    fts_active: bool,
) -> BistreResult<bool> {
    let (expected_id, payload_json) =
        compute_node_id_json(&node.thread_id, node.kind, &node.parents, &node.payload)?;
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
        crate::search::sync_node_cjk_insert(tx, tx.last_insert_rowid(), content, fts_active)?;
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
const EDGE_BATCH_CHUNK: usize = 128;
const CJK_BATCH_CHUNK: usize = 128;

pub(super) fn build_multi_values_sql(
    prefix: &str,
    cols: usize,
    rows: usize,
    suffix: &str,
) -> String {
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

fn bind_exec_nodes_stmt(
    stmt: &mut rusqlite::Statement<'_>,
    chunk: &[(DagNode, String)],
    collect_rowids: bool,
    rowids_out: &mut Vec<i64>,
) -> BistreResult<()> {
    let mut idx = 1_usize;
    for (node, payload_json) in chunk {
        let id_hex = node.id.to_hex();
        let primary_parent = node.parents.first().map(NodeId::to_hex);
        let (role, content, provider_meta_json) = extract_node_columns(&node.payload);
        stmt.raw_bind_parameter(idx, id_hex.as_str())
            .map_err(crate::durability::map_sqlite_err)?;
        stmt.raw_bind_parameter(idx + 1, node.thread_id.as_ref())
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
    if collect_rowids {
        let mut rows = stmt.raw_query();
        while let Some(row) = rows.next().map_err(crate::durability::map_sqlite_err)? {
            rowids_out.push(row.get(0).map_err(crate::durability::map_sqlite_err)?);
        }
    } else {
        stmt.raw_execute()
            .map_err(crate::durability::map_sqlite_err)?;
    }
    Ok(())
}

fn insert_nodes_chunk(
    tx: &Transaction<'_>,
    chunk: &[(DagNode, String)],
    collect_rowids: bool,
    rowids_out: &mut Vec<i64>,
) -> BistreResult<()> {
    let suffix = if collect_rowids {
        " RETURNING rowid"
    } else {
        ""
    };
    let sql = build_multi_values_sql(
        "INSERT INTO nodes (id, thread_id, parent_id, kind, role, content, provider_meta_json, payload_json, created_at_ms) VALUES ",
        9,
        chunk.len(),
        suffix,
    );
    if chunk.len() == NODE_BATCH_CHUNK {
        let mut stmt = tx
            .prepare_cached(&sql)
            .map_err(crate::durability::map_sqlite_err)?;
        bind_exec_nodes_stmt(&mut stmt, chunk, collect_rowids, rowids_out)
    } else {
        let mut stmt = tx
            .prepare(&sql)
            .map_err(crate::durability::map_sqlite_err)?;
        bind_exec_nodes_stmt(&mut stmt, chunk, collect_rowids, rowids_out)
    }
}

fn bind_exec_edges_stmt(
    stmt: &mut rusqlite::Statement<'_>,
    chunk: &[(&str, NodeId, NodeId, i64)],
) -> BistreResult<()> {
    let mut idx = 1_usize;
    for &(thread_id, child_id, parent_id, ord) in chunk {
        let child_hex = child_id.to_hex();
        let parent_hex = parent_id.to_hex();
        stmt.raw_bind_parameter(idx, thread_id)
            .map_err(crate::durability::map_sqlite_err)?;
        stmt.raw_bind_parameter(idx + 1, child_hex.as_str())
            .map_err(crate::durability::map_sqlite_err)?;
        stmt.raw_bind_parameter(idx + 2, parent_hex.as_str())
            .map_err(crate::durability::map_sqlite_err)?;
        stmt.raw_bind_parameter(idx + 3, ord)
            .map_err(crate::durability::map_sqlite_err)?;
        idx += 4;
    }
    stmt.raw_execute()
        .map_err(crate::durability::map_sqlite_err)?;
    Ok(())
}

fn insert_edges_chunk(
    tx: &Transaction<'_>,
    chunk: &[(&str, NodeId, NodeId, i64)],
) -> BistreResult<()> {
    let sql = build_multi_values_sql(
        "INSERT INTO dag_edges (thread_id, child_id, parent_id, ord) VALUES ",
        4,
        chunk.len(),
        "",
    );
    if chunk.len() == EDGE_BATCH_CHUNK {
        let mut stmt = tx
            .prepare_cached(&sql)
            .map_err(crate::durability::map_sqlite_err)?;
        bind_exec_edges_stmt(&mut stmt, chunk)
    } else {
        let mut stmt = tx
            .prepare(&sql)
            .map_err(crate::durability::map_sqlite_err)?;
        bind_exec_edges_stmt(&mut stmt, chunk)
    }
}

fn bind_exec_cjk_stmt(
    stmt: &mut rusqlite::Statement<'_>,
    chunk: &[(i64, String)],
) -> BistreResult<()> {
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

fn insert_cjk_chunk(tx: &Transaction<'_>, chunk: &[(i64, String)]) -> BistreResult<()> {
    let sql = build_multi_values_sql(
        "INSERT INTO nodes_fts_cjk (rowid, content) VALUES ",
        2,
        chunk.len(),
        "",
    );
    if chunk.len() == CJK_BATCH_CHUNK {
        let mut stmt = tx
            .prepare_cached(&sql)
            .map_err(crate::durability::map_sqlite_err)?;
        bind_exec_cjk_stmt(&mut stmt, chunk)
    } else {
        let mut stmt = tx
            .prepare(&sql)
            .map_err(crate::durability::map_sqlite_err)?;
        bind_exec_cjk_stmt(&mut stmt, chunk)
    }
}

/// Inserts a topologically ordered batch of freshly constructed `(DagNode, payload_json)` pairs
/// into a brand-new thread inside `tx`, using phase-separated multi-row inserts so FTS5 flushes
/// once per batch instead of once per node.
pub(crate) fn insert_verified_dag_nodes_batch(
    tx: &Transaction<'_>,
    nodes: &[(DagNode, String)],
    fts_active: bool,
) -> BistreResult<()> {
    if nodes.is_empty() {
        return Ok(());
    }
    let mut rowids = if fts_active {
        Vec::with_capacity(nodes.len())
    } else {
        Vec::new()
    };
    for chunk in nodes.chunks(NODE_BATCH_CHUNK) {
        insert_nodes_chunk(tx, chunk, fts_active, &mut rowids)?;
    }

    let mut edges: Vec<(&str, NodeId, NodeId, i64)> = Vec::with_capacity(nodes.len());
    for (node, _) in nodes {
        for (idx, &parent) in node.parents.iter().enumerate() {
            let ord = i64::try_from(idx).unwrap_or(i64::MAX);
            edges.push((node.thread_id.as_ref(), node.id, parent, ord));
        }
    }
    for chunk in edges.chunks(EDGE_BATCH_CHUNK) {
        insert_edges_chunk(tx, chunk)?;
    }

    if fts_active {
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
