//! SQLite persistence and query facade for the unified Content-Addressed Node DAG (`Schema v25`).

pub(crate) mod migrate;

use std::collections::HashSet;

use bistre_protocol::dag::encode_canonical_payload;
use bistre_protocol::{
    BistreError, BistreResult, DagMigrationReport, DagNode, DagRef, DiagnosticKey, InMemoryDag,
    NodeId, NodeKind, NodePayload, NodeRecord,
};
use rusqlite::{Connection, Transaction, params};

use crate::durability::{err_detail, query_exists};
use crate::thread_repo::exec_cached;
use crate::{MAX_BRANCH_DEPTH, StorageHandle, now_unix_ms, query_all, query_opt};

fn dag_node_exists_on(conn: &Connection, thread_id: &str, id: &str) -> BistreResult<bool> {
    Ok(query_opt(
        conn,
        "SELECT 1 FROM dag_nodes WHERE thread_id = ?1 AND id = ?2",
        params![thread_id, id],
        |_| Ok(true),
    )?
    .unwrap_or(false))
}

pub(crate) fn insert_dag_node_in_tx(
    tx: &Transaction<'_>,
    node: &DagNode,
    legacy_id: Option<&str>,
) -> BistreResult<bool> {
    node.verify_id()?;
    if dag_node_exists_on(tx, &node.thread_id, node.id.as_str())? {
        return Ok(false);
    }
    let mut seen = HashSet::with_capacity(node.parents.len());
    for parent in &node.parents {
        if parent == &node.id || !seen.insert(parent) {
            return Err(err_detail(
                DiagnosticKey::InvalidInput,
                "dag_invalid_parent",
            ));
        }
        if !dag_node_exists_on(tx, &node.thread_id, parent.as_str())? {
            let other = query_exists(
                tx,
                "SELECT EXISTS(SELECT 1 FROM dag_nodes WHERE id = ?1)",
                parent.as_str(),
            )?;
            return Err(if other {
                BistreError::new(DiagnosticKey::StorageParentThreadMismatch)
            } else {
                err_detail(DiagnosticKey::StorageNotFound, "dag_parent_missing")
            });
        }
    }
    let payload_json = encode_canonical_payload(&node.payload)?;
    let changed = exec_cached(
        tx,
        "INSERT OR IGNORE INTO dag_nodes (thread_id, id, kind, payload_json, legacy_id, created_at_ms) VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
        params![
            &node.thread_id,
            node.id.as_str(),
            node.kind.as_str(),
            payload_json,
            legacy_id.or_else(|| node.payload.legacy_id()),
            node.created_at_ms
        ],
    )?;
    for (idx, parent) in node.parents.iter().enumerate() {
        let ord = i64::try_from(idx).unwrap_or(i64::MAX);
        exec_cached(
            tx,
            "INSERT OR IGNORE INTO dag_edges (thread_id, child_id, parent_id, ord) VALUES (?1, ?2, ?3, ?4)",
            params![&node.thread_id, node.id.as_str(), parent.as_str(), ord],
        )?;
    }
    Ok(changed > 0)
}

pub(crate) fn upsert_dag_ref_in_tx(tx: &Transaction<'_>, dag_ref: &DagRef) -> BistreResult<()> {
    let name = dag_ref.ref_name.trim();
    if name.is_empty() {
        return Err(err_detail(
            DiagnosticKey::InvalidInput,
            "empty_dag_ref_name",
        ));
    }
    exec_cached(
        tx,
        "INSERT INTO dag_refs (thread_id, ref_name, head_node_id, updated_at_ms) VALUES (?1, ?2, ?3, ?4) ON CONFLICT(thread_id, ref_name) DO UPDATE SET head_node_id = excluded.head_node_id, updated_at_ms = excluded.updated_at_ms",
        params![
            &dag_ref.thread_id,
            name,
            dag_ref.head_node_id.as_str(),
            dag_ref.updated_at_ms
        ],
    )
    .map(|_| ())
}

/// Mirrors a live conversational `NodeRecord` into the content-addressed Node DAG inside the same tx.
pub(crate) fn mirror_legacy_node_in_tx(
    tx: &Transaction<'_>,
    node: &NodeRecord,
) -> BistreResult<NodeId> {
    let mut parents = Vec::new();
    if let Some(pid) = node.parent_id.as_deref()
        && let Some(dag_pid) = find_legacy_id_on(tx, &node.thread_id, pid)?
    {
        parents.push(dag_pid);
    }
    let payload = NodePayload::Message {
        role: node.role,
        content: node.content.clone(),
        provider_meta_json: node.provider_meta_json.clone(),
        sub_run_id: None,
        legacy_node_id: Some(node.id.clone()),
    };
    let dag_node = DagNode::new(node.thread_id.clone(), parents, payload, node.created_at_ms)?;
    insert_dag_node_in_tx(tx, &dag_node, Some(&node.id))?;
    upsert_dag_ref_in_tx(
        tx,
        &DagRef {
            thread_id: node.thread_id.clone(),
            ref_name: "main".to_owned(),
            head_node_id: dag_node.id.clone(),
            updated_at_ms: node.created_at_ms,
        },
    )?;
    Ok(dag_node.id)
}

type RawNodeRow = (String, String, String, String, i64);

fn map_raw_node_row(r: &rusqlite::Row<'_>) -> rusqlite::Result<RawNodeRow> {
    Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?))
}

fn map_dag_ref_row(r: &rusqlite::Row<'_>) -> rusqlite::Result<(String, String, String, i64)> {
    Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?))
}

fn decode_dag_ref(
    (thread_id, ref_name, head, updated_at_ms): (String, String, String, i64),
) -> BistreResult<DagRef> {
    Ok(DagRef {
        thread_id,
        ref_name,
        head_node_id: NodeId::parse(&head)?,
        updated_at_ms,
    })
}

fn find_legacy_id_on(
    conn: &Connection,
    thread_id: &str,
    legacy_id: &str,
) -> BistreResult<Option<NodeId>> {
    let raw = query_opt(
        conn,
        "SELECT id FROM dag_nodes WHERE thread_id = ?1 AND legacy_id = ?2 LIMIT 1",
        params![thread_id, legacy_id],
        |r| r.get::<_, String>(0),
    )?;
    raw.as_deref().map(NodeId::parse).transpose()
}

fn load_dag_parents(
    conn: &Connection,
    thread_id: &str,
    child_id: &str,
) -> BistreResult<Vec<NodeId>> {
    let raws = query_all(
        conn,
        "SELECT parent_id FROM dag_edges WHERE thread_id = ?1 AND child_id = ?2 ORDER BY ord ASC",
        params![thread_id, child_id],
        |r| r.get::<_, String>(0),
    )?;
    raws.into_iter().map(|s| NodeId::parse(&s)).collect()
}

const SELECT_DAG_NODE: &str =
    "SELECT thread_id, id, kind, payload_json, created_at_ms FROM dag_nodes";

fn decode_dag_node(conn: &Connection, row: RawNodeRow) -> BistreResult<DagNode> {
    let (thread_id, id_raw, kind_raw, payload_json, created_at_ms) = row;
    let id = NodeId::parse(&id_raw)?;
    let parents = load_dag_parents(conn, &thread_id, &id_raw)?;
    let payload: NodePayload = serde_json::from_str(&payload_json)
        .map_err(|_| err_detail(DiagnosticKey::InternalError, crate::STORAGE_DETAIL_CORRUPT))?;
    Ok(DagNode {
        id,
        thread_id,
        parents,
        kind: NodeKind::parse(&kind_raw),
        payload,
        created_at_ms,
    })
}

fn load_dag_node_by_id(
    conn: &Connection,
    thread_id: &str,
    id: &str,
) -> BistreResult<Option<DagNode>> {
    let sql = format!("{SELECT_DAG_NODE} WHERE thread_id = ?1 AND id = ?2");
    query_opt(conn, &sql, params![thread_id, id], map_raw_node_row)?
        .map(|r| decode_dag_node(conn, r))
        .transpose()
}

impl StorageHandle {
    /// Persists a content-addressed [`DagNode`] and its parent edges atomically.
    pub fn put_dag_node(&self, node: DagNode) -> BistreResult<DagNode> {
        self.write_tx(move |tx| {
            insert_dag_node_in_tx(tx, &node, None)?;
            Ok(node)
        })
    }

    /// Fetches a single [`DagNode`] by `(thread_id, id)`.
    pub fn get_dag_node(&self, thread_id: &str, id: &NodeId) -> BistreResult<Option<DagNode>> {
        load_dag_node_by_id(&*self.open_reader()?, thread_id, id.as_str())
    }

    /// Lists DAG nodes for `thread_id`, optionally filtered by [`NodeKind`], oldest first.
    pub fn list_dag_nodes(
        &self,
        thread_id: &str,
        kind: Option<NodeKind>,
    ) -> BistreResult<Vec<DagNode>> {
        let conn = self.open_reader()?;
        let sql = format!(
            "{SELECT_DAG_NODE} WHERE thread_id = ?1 AND (?2 IS NULL OR kind = ?2) ORDER BY created_at_ms ASC, rowid ASC"
        );
        query_all(
            &conn,
            &sql,
            params![thread_id, kind.map(NodeKind::as_str)],
            map_raw_node_row,
        )?
        .into_iter()
        .map(|r| decode_dag_node(&conn, r))
        .collect()
    }

    /// Walks primary-parent links from `head_id` back to root, returning root-to-head order.
    pub fn walk_dag_branch(&self, thread_id: &str, head_id: &NodeId) -> BistreResult<Vec<DagNode>> {
        let conn = self.open_reader()?;
        let mut out = Vec::new();
        let mut visited = HashSet::new();
        let mut cursor = Some(head_id.clone());
        let max_depth = usize::try_from(MAX_BRANCH_DEPTH).unwrap_or(100_000);
        while let Some(id) = cursor {
            if out.len() >= max_depth || !visited.insert(id.clone()) {
                return Err(err_detail(
                    DiagnosticKey::InvalidInput,
                    "dag_cycle_detected",
                ));
            }
            let node = load_dag_node_by_id(&conn, thread_id, id.as_str())?
                .ok_or_else(|| err_detail(DiagnosticKey::StorageNotFound, "dag_node_missing"))?;
            cursor = node.parents.first().cloned();
            out.push(node);
        }
        out.reverse();
        Ok(out)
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
        query_opt(
            &*self.open_reader()?,
            "SELECT thread_id, ref_name, head_node_id, updated_at_ms FROM dag_refs WHERE thread_id = ?1 AND ref_name = ?2",
            params![thread_id, ref_name],
            map_dag_ref_row,
        )?
        .map(decode_dag_ref)
        .transpose()
    }

    /// Lists all named head references belonging to `thread_id`.
    pub fn list_dag_refs(&self, thread_id: &str) -> BistreResult<Vec<DagRef>> {
        query_all(
            &*self.open_reader()?,
            "SELECT thread_id, ref_name, head_node_id, updated_at_ms FROM dag_refs WHERE thread_id = ?1 ORDER BY ref_name ASC",
            [thread_id],
            map_dag_ref_row,
        )?
        .into_iter()
        .map(decode_dag_ref)
        .collect()
    }

    /// Runs the idempotent legacy-to-DAG migration inside one `BEGIN IMMEDIATE` transaction.
    pub fn migrate_legacy_silos_to_dag(&self) -> BistreResult<DagMigrationReport> {
        self.write_tx(migrate::migrate_legacy_silos_in_tx)
    }

    /// Atomically persists a `BranchFold` node, any re-anchored tail nodes, and updates `ref_name`.
    pub fn persist_branch_fold(
        &self,
        fold_node: &DagNode,
        reanchored_tail: &[DagNode],
        ref_name: Option<&str>,
    ) -> BistreResult<NodeId> {
        let (fold, tail, rname) = (
            fold_node.clone(),
            reanchored_tail.to_vec(),
            ref_name.map(str::to_owned),
        );
        self.write_tx(move |tx| {
            insert_dag_node_in_tx(tx, &fold, None)?;
            let mut head_id = fold.id.clone();
            for node in &tail {
                insert_dag_node_in_tx(tx, node, None)?;
                head_id = node.id.clone();
            }
            if let Some(ref_name) = rname {
                upsert_dag_ref_in_tx(
                    tx,
                    &DagRef {
                        thread_id: fold.thread_id.clone(),
                        ref_name,
                        head_node_id: head_id.clone(),
                        updated_at_ms: fold.created_at_ms,
                    },
                )?;
            }
            Ok(head_id)
        })
    }

    /// Loads all DAG nodes and refs for `thread_id` into an [`InMemoryDag`] in insertion order.
    pub fn load_thread_dag(&self, thread_id: &str) -> BistreResult<InMemoryDag> {
        let conn = self.open_reader()?;
        let sql = format!("{SELECT_DAG_NODE} WHERE thread_id = ?1 ORDER BY rowid ASC");
        let mut dag = InMemoryDag::new();
        for row in query_all(&conn, &sql, [thread_id], map_raw_node_row)? {
            dag.insert(decode_dag_node(&conn, row)?)?;
        }
        for r in self.list_dag_refs(thread_id)? {
            dag.set_ref(r.thread_id, &r.ref_name, r.head_node_id, r.updated_at_ms)?;
        }
        Ok(dag)
    }

    /// Deletes a named head reference in `dag_refs` without modifying immutable `dag_nodes`.
    pub fn delete_dag_ref(&self, thread_id: &str, ref_name: &str) -> BistreResult<()> {
        let (tid, name) = (thread_id.to_owned(), ref_name.trim().to_owned());
        self.write_tx(move |tx| {
            let sql = "DELETE FROM dag_refs WHERE thread_id = ?1 AND ref_name = ?2";
            exec_cached(tx, sql, params![&tid, &name]).map(|_| ())
        })
    }

    /// Ensures every legacy [`NodeRecord`] in `branch` is mirrored in `dag_nodes` and returns
    /// the [`NodeId`] of the last mirrored node.
    pub fn ensure_legacy_branch_in_dag(
        &self,
        branch: &[NodeRecord],
    ) -> BistreResult<Option<NodeId>> {
        let records = branch.to_vec();
        self.write_tx(move |tx| {
            let mut last_id = None;
            for node in &records {
                last_id = Some(match find_legacy_id_on(tx, &node.thread_id, &node.id)? {
                    Some(existing) => existing,
                    None => mirror_legacy_node_in_tx(tx, node)?,
                });
            }
            Ok(last_id)
        })
    }
}
