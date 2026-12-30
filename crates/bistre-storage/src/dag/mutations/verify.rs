//! Post-rewrite DAG node lookup, folded-span counting, and invariant verification.

use std::collections::{HashMap, HashSet};

use bistre_protocol::{BistreResult, DagNode, DiagnosticKey, NodeId, NodeKind, NodePayload};
use rusqlite::Transaction;

use super::super::get_dag_node_on;
use crate::MAX_BRANCH_DEPTH;
use crate::durability::err_detail;
use crate::node_lookup::SnapshotConn;

pub(super) struct PostRewriteStore<'a, 'tx> {
    tx: &'a Transaction<'tx>,
    thread_id: &'a str,
    deleted_id: &'a str,
    doomed_old_ids: HashSet<String>,
    rewritten_by_id: HashMap<NodeId, DagNode>,
    existing_cache: HashMap<NodeId, DagNode>,
}

impl<'a, 'tx> PostRewriteStore<'a, 'tx> {
    pub(super) fn new(
        tx: &'a Transaction<'tx>,
        thread_id: &'a str,
        deleted_id: &'a str,
        doomed_old_ids: HashSet<String>,
        capacity: usize,
    ) -> Self {
        Self {
            tx,
            thread_id,
            deleted_id,
            doomed_old_ids,
            rewritten_by_id: HashMap::with_capacity(capacity),
            existing_cache: HashMap::new(),
        }
    }

    pub(super) fn insert_rewritten(&mut self, node: DagNode) {
        self.rewritten_by_id.insert(node.id, node);
    }

    pub(super) fn get(&mut self, id: &NodeId) -> BistreResult<Option<DagNode>> {
        if let Some(node) = self.rewritten_by_id.get(id) {
            return Ok(Some(node.clone()));
        }
        let id_hex = id.to_hex();
        if id_hex.as_str() == self.deleted_id || self.doomed_old_ids.contains(id_hex.as_str()) {
            return Ok(None);
        }
        if let Some(node) = self.existing_cache.get(id) {
            return Ok(Some(node.clone()));
        }
        let loaded = get_dag_node_on(SnapshotConn::from_tx(self.tx), self.thread_id, id)?;
        if let Some(ref node) = loaded {
            self.existing_cache.insert(*id, node.clone());
        }
        Ok(loaded)
    }
}

/// Walks the rewritten folded span from `folded_branch_head` back to `fold_ancestor` (exclusive),
/// summing node counts using the same cumulative rule as `cumulative_folded_count`.
pub(super) fn compute_folded_span_count(
    store: &mut PostRewriteStore<'_, '_>,
    fold_ancestor: Option<NodeId>,
    folded_branch_head: NodeId,
) -> BistreResult<u32> {
    let max_steps = usize::try_from(MAX_BRANCH_DEPTH).unwrap_or(usize::MAX);
    let mut cursor = Some(folded_branch_head);
    let mut visited = HashSet::new();
    let mut total = 0_u32;
    let mut steps = 0_usize;

    while let Some(node_id) = cursor {
        if fold_ancestor == Some(node_id) {
            return Ok(total);
        }
        if steps >= max_steps {
            return Err(err_detail(
                DiagnosticKey::InvalidInput,
                "dag_traversal_limit",
            ));
        }
        if !visited.insert(node_id) {
            return Err(err_detail(
                DiagnosticKey::InvalidInput,
                "dag_cycle_detected",
            ));
        }
        steps += 1;
        let Some(node) = store.get(&node_id)? else {
            return Err(err_detail(
                DiagnosticKey::InvalidInput,
                "dag_dangling_folded_branch_head",
            ));
        };
        if let NodePayload::BranchFold {
            folded_branch_head: inner_head,
            folded_count,
            ..
        } = node.payload.as_ref()
        {
            total = total.saturating_add(*folded_count);
            cursor = node.parents.first().copied().filter(|p| p != inner_head);
        } else {
            total = total.saturating_add(1);
            cursor = node.parents.first().copied();
        }
    }

    if fold_ancestor.is_some() {
        return Err(err_detail(
            DiagnosticKey::InvalidInput,
            "dag_fold_ancestor_unreachable",
        ));
    }
    Ok(total)
}

/// Verifies `BranchFold` and re-anchored tail invariants inside a branch-fold write transaction
/// before advancing `threads.active_head_node_id`.
pub(crate) fn verify_branch_fold_nodes_in_tx(
    tx: &Transaction<'_>,
    thread_id: &str,
    fold: &DagNode,
    tail: &[DagNode],
) -> BistreResult<()> {
    if fold.kind != NodeKind::BranchFold {
        return Err(err_detail(
            DiagnosticKey::InvalidInput,
            "dag_invalid_branch_fold",
        ));
    }
    let mut nodes = Vec::with_capacity(tail.len().saturating_add(1));
    nodes.push(fold.clone());
    nodes.extend_from_slice(tail);
    let mut store = PostRewriteStore::new(tx, thread_id, "", HashSet::new(), nodes.len());
    for node in &nodes {
        store.insert_rewritten(node.clone());
    }
    verify_rewritten_dag(&mut store, &nodes)
}

/// Deterministic post-rewrite DAG invariant verifier run before committing rewritten nodes.
/// Rejects multi-parent `Message` nodes, dangling parent or `folded_branch_head` pointers,
/// invalid `BranchFold` parent structure, and mismatched `folded_count` values.
pub(super) fn verify_rewritten_dag(
    store: &mut PostRewriteStore<'_, '_>,
    rewritten: &[DagNode],
) -> BistreResult<()> {
    for node in rewritten {
        if node.kind == NodeKind::Message && node.parents.len() > 1 {
            return Err(err_detail(
                DiagnosticKey::InvalidInput,
                "dag_message_multiple_parents",
            ));
        }
        for &parent in &node.parents {
            if parent == node.id {
                return Err(err_detail(
                    DiagnosticKey::InvalidInput,
                    "dag_invalid_parent",
                ));
            }
            if store.get(&parent)?.is_none() {
                return Err(err_detail(
                    DiagnosticKey::InvalidInput,
                    "dag_dangling_parent",
                ));
            }
        }
        if let NodePayload::BranchFold {
            folded_branch_head,
            folded_count,
            ..
        } = node.payload.as_ref()
        {
            verify_branch_fold_invariants(store, node, *folded_branch_head, *folded_count)?;
        }
    }
    Ok(())
}

fn verify_branch_fold_invariants(
    store: &mut PostRewriteStore<'_, '_>,
    node: &DagNode,
    folded_branch_head: NodeId,
    folded_count: u32,
) -> BistreResult<()> {
    let fold_ancestor = match node.parents.as_slice() {
        [head] if *head == folded_branch_head => None,
        [anc, head] if *head == folded_branch_head && anc != head => Some(*anc),
        _ => {
            return Err(err_detail(
                DiagnosticKey::InvalidInput,
                "dag_invalid_branch_fold",
            ));
        }
    };
    if store.get(&folded_branch_head)?.is_none() {
        return Err(err_detail(
            DiagnosticKey::InvalidInput,
            "dag_dangling_folded_branch_head",
        ));
    }
    if folded_count == 0 {
        return Err(err_detail(
            DiagnosticKey::InvalidInput,
            "dag_invalid_folded_count",
        ));
    }
    let expected_count = compute_folded_span_count(store, fold_ancestor, folded_branch_head)?;
    if expected_count != folded_count {
        return Err(err_detail(
            DiagnosticKey::InvalidInput,
            "dag_folded_count_mismatch",
        ));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use bistre_protocol::NodeRole;
    use rusqlite::Connection;

    type TestResult = Result<(), Box<dyn std::error::Error>>;

    fn msg(
        thread_id: &str,
        parents: Vec<NodeId>,
        text: &str,
        ts: i64,
    ) -> Result<DagNode, Box<dyn std::error::Error>> {
        Ok(DagNode::new(
            thread_id.to_owned(),
            parents,
            NodePayload::Message {
                role: NodeRole::User,
                content: text.to_owned(),
                provider_meta_json: None,
                sub_run_id: None,
                legacy_node_id: None,
            },
            ts,
        )?)
    }

    fn open_empty_dag_conn() -> Result<Connection, Box<dyn std::error::Error>> {
        let conn = Connection::open_in_memory()?;
        conn.execute_batch(
            "CREATE TABLE nodes (
                id TEXT PRIMARY KEY,
                thread_id TEXT NOT NULL,
                parent_id TEXT,
                kind TEXT NOT NULL,
                role TEXT NOT NULL,
                content TEXT NOT NULL,
                provider_meta_json TEXT,
                payload_json TEXT NOT NULL,
                created_at_ms INTEGER NOT NULL
            );
            CREATE TABLE dag_edges (
                thread_id TEXT NOT NULL,
                child_id TEXT NOT NULL,
                parent_id TEXT NOT NULL,
                ord INTEGER NOT NULL
            );",
        )?;
        Ok(conn)
    }

    #[test]
    fn verifier_rejects_multi_parent_message() -> TestResult {
        let mut conn = open_empty_dag_conn()?;
        let tx = conn.transaction()?;
        let p1 = msg("t1", vec![], "p1", 1)?;
        let p2 = msg("t1", vec![p1.id], "p2", 2)?;
        let bad = msg("t1", vec![p1.id, p2.id], "bad", 3)?;
        let mut store = PostRewriteStore::new(&tx, "t1", "", HashSet::new(), 3);
        store.insert_rewritten(p1);
        store.insert_rewritten(p2);
        store.insert_rewritten(bad.clone());

        let err = verify_rewritten_dag(&mut store, &[bad])
            .err()
            .ok_or("must reject multi-parent")?;
        assert_eq!(err.key, DiagnosticKey::InvalidInput);
        assert_eq!(
            err.detail_code.as_deref(),
            Some("dag_message_multiple_parents")
        );
        Ok(())
    }

    #[test]
    fn verifier_rejects_dangling_folded_branch_head() -> TestResult {
        let mut conn = open_empty_dag_conn()?;
        let tx = conn.transaction()?;
        let deleted = msg("t1", vec![], "gone", 1)?;
        let deleted_hex = deleted.id.to_hex().as_str().to_owned();
        let fold = DagNode::new(
            "t1".to_owned(),
            vec![deleted.id],
            NodePayload::BranchFold {
                summary: "sum".to_owned(),
                folded_branch_head: deleted.id,
                folded_count: 1,
            },
            2,
        )?;
        let mut store = PostRewriteStore::new(&tx, "t1", &deleted_hex, HashSet::new(), 1);
        store.insert_rewritten(fold.clone());

        let err = verify_rewritten_dag(&mut store, &[fold])
            .err()
            .ok_or("must reject dangling head")?;
        assert_eq!(err.key, DiagnosticKey::InvalidInput);
        Ok(())
    }

    #[test]
    fn verifier_rejects_mismatched_folded_count() -> TestResult {
        let mut conn = open_empty_dag_conn()?;
        let tx = conn.transaction()?;
        let m1 = msg("t1", vec![], "m1", 1)?;
        let fold = DagNode::new(
            "t1".to_owned(),
            vec![m1.id],
            NodePayload::BranchFold {
                summary: "sum".to_owned(),
                folded_branch_head: m1.id,
                folded_count: 2,
            },
            2,
        )?;
        let mut store = PostRewriteStore::new(&tx, "t1", "", HashSet::new(), 2);
        store.insert_rewritten(m1);
        store.insert_rewritten(fold.clone());

        let err = verify_rewritten_dag(&mut store, &[fold])
            .err()
            .ok_or("must reject stale folded_count")?;
        assert_eq!(err.key, DiagnosticKey::InvalidInput);
        assert_eq!(
            err.detail_code.as_deref(),
            Some("dag_folded_count_mismatch")
        );
        Ok(())
    }
}
