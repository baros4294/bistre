//! SQLite persistence and query facade for the unified Content-Addressed Node DAG (`Schema v25`).

pub(crate) mod migrate;

use std::collections::HashSet;

use bistre_protocol::dag::encode_canonical_payload;
use bistre_protocol::{
    BistreError, BistreResult, DagMigrationReport, DagNode, DagRef, DiagnosticKey, NodeId,
    NodeKind, NodePayload, NodeRecord,
};
use rusqlite::{Connection, Transaction, params};

use crate::durability::{err_detail, query_exists};
use crate::thread_repo::exec_cached;
use crate::{MAX_BRANCH_DEPTH, StorageHandle, now_unix_ms, query_all, query_opt};

pub(crate) fn insert_dag_node_in_tx(
    tx: &Transaction<'_>,
    node: &DagNode,
    legacy_id: Option<&str>,
) -> BistreResult<bool> {
    node.verify_id()?;
    let exists: bool = query_opt(
        tx,
        "SELECT 1 FROM dag_nodes WHERE thread_id = ?1 AND id = ?2",
        params![&node.thread_id, node.id.as_str()],
        |_| Ok(true),
    )?
    .unwrap_or(false);
    if exists {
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
        let found: bool = query_opt(
            tx,
            "SELECT 1 FROM dag_nodes WHERE thread_id = ?1 AND id = ?2",
            params![&node.thread_id, parent.as_str()],
            |_| Ok(true),
        )?
        .unwrap_or(false);
        if !found {
            let other_thread = query_exists(
                tx,
                "SELECT EXISTS(SELECT 1 FROM dag_nodes WHERE id = ?1)",
                parent.as_str(),
            )?;
            let err = if other_thread {
                BistreError::new(DiagnosticKey::StorageParentThreadMismatch)
            } else {
                err_detail(DiagnosticKey::StorageNotFound, "dag_parent_missing")
            };
            return Err(err);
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
) -> BistreResult<()> {
    let mut parents = Vec::new();
    if let Some(pid) = node.parent_id.as_deref()
        && let Some(raw_id) = query_opt(
            tx,
            "SELECT id FROM dag_nodes WHERE thread_id = ?1 AND legacy_id = ?2 LIMIT 1",
            params![&node.thread_id, pid],
            |r| r.get::<_, String>(0),
        )?
    {
        parents.push(NodeId::parse(&raw_id)?);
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
            head_node_id: dag_node.id,
            updated_at_ms: node.created_at_ms,
        },
    )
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

fn decode_dag_node(
    conn: &Connection,
    row: (String, String, String, String, i64),
) -> BistreResult<DagNode> {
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
        let conn = self.open_reader()?;
        let row = query_opt(
            &conn,
            "SELECT thread_id, id, kind, payload_json, created_at_ms FROM dag_nodes WHERE thread_id = ?1 AND id = ?2",
            params![thread_id, id.as_str()],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)),
        )?;
        row.map(|r| decode_dag_node(&conn, r)).transpose()
    }

    /// Lists DAG nodes for `thread_id`, optionally filtered by [`NodeKind`], oldest first.
    pub fn list_dag_nodes(
        &self,
        thread_id: &str,
        kind: Option<NodeKind>,
    ) -> BistreResult<Vec<DagNode>> {
        let conn = self.open_reader()?;
        let kind_str = kind.map(NodeKind::as_str);
        let rows = query_all(
            &conn,
            "SELECT thread_id, id, kind, payload_json, created_at_ms FROM dag_nodes WHERE thread_id = ?1 AND (?2 IS NULL OR kind = ?2) ORDER BY created_at_ms ASC, rowid ASC",
            params![thread_id, kind_str],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)),
        )?;
        rows.into_iter()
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
            let row = query_opt(
                &conn,
                "SELECT thread_id, id, kind, payload_json, created_at_ms FROM dag_nodes WHERE thread_id = ?1 AND id = ?2",
                params![thread_id, id.as_str()],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)),
            )?
            .ok_or_else(|| err_detail(DiagnosticKey::StorageNotFound, "dag_node_missing"))?;
            let node = decode_dag_node(&conn, row)?;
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
        let row = query_opt(
            &*self.open_reader()?,
            "SELECT thread_id, ref_name, head_node_id, updated_at_ms FROM dag_refs WHERE thread_id = ?1 AND ref_name = ?2",
            params![thread_id, ref_name],
            |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, String>(1)?,
                    r.get::<_, String>(2)?,
                    r.get::<_, i64>(3)?,
                ))
            },
        )?;
        row.map(|(t, name, head, ts)| {
            Ok(DagRef {
                thread_id: t,
                ref_name: name,
                head_node_id: NodeId::parse(&head)?,
                updated_at_ms: ts,
            })
        })
        .transpose()
    }

    /// Lists all named head references belonging to `thread_id`.
    pub fn list_dag_refs(&self, thread_id: &str) -> BistreResult<Vec<DagRef>> {
        let rows = query_all(
            &*self.open_reader()?,
            "SELECT thread_id, ref_name, head_node_id, updated_at_ms FROM dag_refs WHERE thread_id = ?1 ORDER BY ref_name ASC",
            [thread_id],
            |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, String>(1)?,
                    r.get::<_, String>(2)?,
                    r.get::<_, i64>(3)?,
                ))
            },
        )?;
        rows.into_iter()
            .map(|(t, name, head, ts)| {
                Ok(DagRef {
                    thread_id: t,
                    ref_name: name,
                    head_node_id: NodeId::parse(&head)?,
                    updated_at_ms: ts,
                })
            })
            .collect()
    }

    /// Runs the idempotent legacy-to-DAG migration inside one `BEGIN IMMEDIATE` transaction.
    pub fn migrate_legacy_silos_to_dag(&self) -> BistreResult<DagMigrationReport> {
        self.write_tx(migrate::migrate_legacy_silos_in_tx)
    }
}
