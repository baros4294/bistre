//! SQLite persistence and query facade for the unified Content-Addressed Node DAG (`Schema v1`).
//!
//! All conversational and structured DAG nodes live in the single canonical `nodes` table,
//! linked by `dag_edges` and lightweight named head pointers in `dag_refs`. Batch edge loading
//! eliminates N+1 queries on `load_thread_dag` and `list_dag_nodes`.

pub(crate) mod mutations;
mod read;
mod write;

use bistre_protocol::{
    BistreError, BistreResult, DagNode, DagRef, DiagnosticKey, InMemoryDag, NodeId, NodeKind,
};
use rusqlite::params;

use crate::durability::err_detail;
use crate::node_lookup::with_deferred_snapshot;
use crate::thread_repo::exec_cached;
use crate::{StorageHandle, now_unix_ms, query_opt};

pub(crate) use read::list_dag_nodes_on;
#[cfg(test)]
pub(crate) use read::{
    LIST_DAG_NODES_BY_KIND_SQL, LIST_DAG_NODES_SQL, WALK_DAG_BRANCH_SQL,
    try_fast_decode_message_payload,
};
use read::{
    decode_dag_node_with_parents, get_dag_node_on, get_dag_ref_on, list_dag_refs_on,
    load_thread_dag_on, load_thread_edges_map, map_raw_node_row, select_dag_node_sql,
    walk_dag_branch_on,
};
use write::build_multi_values_sql;
pub(crate) use write::{
    insert_dag_node_in_tx, insert_verified_dag_nodes_batch_in_tx, upsert_dag_ref_in_tx,
};

/// Typed `BistreError::detail_code` returned when `persist_branch_fold` observes that
/// `threads.active_head_node_id` no longer matches the caller's `expected_head_id`.
pub const STORAGE_DETAIL_HEAD_CONFLICT: &str = "branch_fold_head_conflict";

impl StorageHandle {
    /// Persists a content-addressed [`DagNode`] and its parent edges atomically.
    pub fn put_dag_node(&self, node: DagNode) -> BistreResult<DagNode> {
        let shared = std::sync::Arc::clone(&self.shared);
        self.write_node_change_tx(move |tx| {
            insert_dag_node_in_tx(tx, &node, shared.fts_active())?;
            Ok(node.clone())
        })
    }

    /// Fetches a single [`DagNode`] by `(thread_id, id)`.
    pub fn get_dag_node(&self, thread_id: &str, id: &NodeId) -> BistreResult<Option<DagNode>> {
        with_deferred_snapshot(self, "get_dag_node", |snap| {
            get_dag_node_on(snap, thread_id, id)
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
        get_dag_ref_on(&*self.open_reader()?, thread_id, ref_name)
    }

    /// Lists all named head references belonging to `thread_id`.
    pub fn list_dag_refs(&self, thread_id: &str) -> BistreResult<Vec<DagRef>> {
        list_dag_refs_on(&*self.open_reader()?, thread_id)
    }

    /// Atomically verifies `threads.active_head_node_id == expected_head_id` and DAG invariants
    /// over the `BranchFold` and re-anchored tail, persists those nodes, remaps side-table/`kv_meta`
    /// rows for `tail_id_map`, advances `dag_refs` `main` and `threads.active_head_node_id`, and
    /// verifies remapped rows resolve on the committed head's lineage.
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
        let shared = std::sync::Arc::clone(&self.shared);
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
            mutations::verify_branch_fold_nodes_in_tx(tx, &fold.thread_id, &fold, &tail)?;
            let fts_active = shared.fts_active();
            for node in std::iter::once(&fold).chain(&tail) {
                insert_dag_node_in_tx(tx, node, fts_active)?;
            }
            let head_id = tail.last().unwrap_or(&fold).id;
            let head_hex = head_id.to_hex();
            mutations::remap_fold_tail_side_tables_in_tx(tx, &fold.thread_id, &remap)?;
            upsert_dag_ref_in_tx(
                tx,
                &DagRef {
                    thread_id: fold.thread_id.as_ref().to_owned(),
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
            load_thread_dag_on(snap, thread_id)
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
