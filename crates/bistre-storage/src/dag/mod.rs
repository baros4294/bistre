//! SQLite persistence and query facade for the unified Content-Addressed Node DAG (`Schema v1`).
//!
//! All conversational and structured DAG nodes live in the single canonical `nodes` table,
//! linked by `dag_edges` and lightweight named head pointers in `dag_refs`. Batch edge loading
//! eliminates N+1 queries on `load_thread_dag` and `list_dag_nodes`.

pub(crate) mod mutations;
mod read;
mod write;

use std::collections::HashSet;

use bistre_protocol::{
    BistreError, BistreResult, DagNode, DagRef, DiagnosticKey, InMemoryDag, NodeId, NodeKind,
    NodePayload,
};
use rusqlite::params;

use crate::durability::err_detail;
use crate::node_lookup::with_deferred_snapshot;
use crate::thread_repo::exec_cached;
use crate::{StorageHandle, now_unix_ms, query_opt};

#[cfg(test)]
pub(crate) use read::{
    LIST_DAG_NODES_BY_KIND_SQL, LIST_DAG_NODES_SQL, LOAD_REACHABLE_DAG_SUBGRAPH_SQL,
    WALK_DAG_BRANCH_SQL, try_fast_decode_message_payload,
};
use read::{
    decode_dag_node_with_parents, get_dag_node_on, get_dag_ref_on, list_dag_refs_on,
    load_thread_dag_on, load_thread_edges_map, map_raw_node_row, select_dag_node_sql,
    walk_dag_branch_on,
};
pub(crate) use read::{
    list_dag_nodes_on, load_reachable_dag_subgraph_on, map_dag_payload_row_at, opt_row_str,
};
use write::build_multi_values_sql;
pub(crate) use write::{
    insert_dag_node_in_tx, insert_verified_dag_nodes_batch_in_tx, upsert_dag_ref_in_tx,
};

/// Typed `BistreError::detail_code` returned when `persist_branch_fold` observes that
/// `threads.active_head_node_id` no longer matches the caller's `expected_head_id`.
pub const STORAGE_DETAIL_HEAD_CONFLICT: &str = "branch_fold_head_conflict";

fn validate_branch_fold_commit(
    fold: &DagNode,
    tail: &[DagNode],
    remap: &[(NodeId, NodeId)],
) -> BistreResult<()> {
    let (folded_branch_head, folded_count) = match (fold.kind, fold.payload.as_ref()) {
        (
            NodeKind::BranchFold,
            NodePayload::BranchFold {
                folded_branch_head,
                folded_count,
                ..
            },
        ) => (*folded_branch_head, *folded_count),
        _ => {
            return Err(err_detail(
                DiagnosticKey::InvalidInput,
                "dag_invalid_branch_fold",
            ));
        }
    };
    if folded_count == 0 {
        return Err(err_detail(
            DiagnosticKey::InvalidInput,
            "dag_invalid_folded_count",
        ));
    }
    let valid_fold_parents = match fold.parents.as_slice() {
        [head] => *head == folded_branch_head,
        [anc, head] => *head == folded_branch_head && anc != head,
        _ => false,
    };
    if !valid_fold_parents {
        return Err(err_detail(
            DiagnosticKey::InvalidInput,
            "dag_invalid_branch_fold",
        ));
    }
    let mut expected_parent = fold.id;
    for node in tail {
        if node.thread_id != fold.thread_id {
            return Err(BistreError::new(DiagnosticKey::StorageParentThreadMismatch));
        }
        if node.parents.as_slice() != [expected_parent] {
            return Err(err_detail(
                DiagnosticKey::InvalidInput,
                "branch_fold_tail_anchor",
            ));
        }
        expected_parent = node.id;
    }
    if !remap.is_empty() {
        if tail.len() != remap.len() {
            return Err(err_detail(
                DiagnosticKey::InvalidInput,
                "branch_fold_tail_mismatch",
            ));
        }
        let mut seen_old = HashSet::with_capacity(remap.len());
        let mut seen_new = HashSet::with_capacity(remap.len());
        for (node, &(old_id, new_id)) in tail.iter().zip(remap) {
            if node.id != new_id || !seen_old.insert(old_id) || !seen_new.insert(new_id) {
                return Err(err_detail(
                    DiagnosticKey::InvalidInput,
                    "branch_fold_tail_mismatch",
                ));
            }
        }
    }
    Ok(())
}

fn collect_folded_span_ids_in_tx(
    tx: &rusqlite::Transaction<'_>,
    fold: &DagNode,
) -> BistreResult<Vec<String>> {
    const SQL: &str = "WITH RECURSIVE span(id, depth) AS (
        SELECT id, 0 FROM nodes WHERE thread_id = ?1 AND id = ?2
        UNION ALL
        SELECT e.parent_id, s.depth + 1
        FROM span s
        CROSS JOIN dag_edges e
          ON e.thread_id = ?1 AND e.child_id = s.id AND e.ord = 0
        CROSS JOIN nodes n
          ON n.thread_id = ?1 AND n.id = e.parent_id
        WHERE s.depth < ?3 AND (?4 IS NULL OR e.parent_id != ?4)
    )
    SELECT id FROM span";
    let NodePayload::BranchFold {
        folded_branch_head, ..
    } = fold.payload.as_ref()
    else {
        return Ok(Vec::new());
    };
    let stop_at_hex = match fold.parents.as_slice() {
        [anc, _] => Some(anc.to_hex().as_str().to_owned()),
        _ => None,
    };
    let head_hex = folded_branch_head.to_hex();
    crate::query_all(
        tx,
        SQL,
        params![
            &fold.thread_id,
            head_hex.as_str(),
            crate::MAX_BRANCH_DEPTH,
            stop_at_hex.as_deref()
        ],
        |row| row.get(0),
    )
}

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
        validate_branch_fold_commit(fold_node, reanchored_tail, tail_id_map)?;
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
            let folded_span_ids = collect_folded_span_ids_in_tx(tx, &fold)?;
            let fts_active = shared.fts_active();
            for node in std::iter::once(&fold).chain(&tail) {
                insert_dag_node_in_tx(tx, node, fts_active)?;
            }
            let head_id = tail.last().unwrap_or(&fold).id;
            let head_hex = head_id.to_hex();
            mutations::remap_fold_tail_side_tables_in_tx(
                tx,
                &fold.thread_id,
                fold.id,
                &folded_span_ids,
                &remap,
            )?;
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
                &folded_span_ids,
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
