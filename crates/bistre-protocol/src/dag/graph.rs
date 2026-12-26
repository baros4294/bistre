//! Pure in-memory Node DAG graph traversal, cycle validation, branching, and head refs.

use std::collections::hash_map::Entry;
use std::collections::{BTreeMap, VecDeque};

use crate::{BistreError, BistreResult, DiagnosticKey};

use super::{DagNode, DagRef, NodeId, NodeIdBuildHasher, NodeIdMap, NodeIdRefSet, NodeIdSet};

/// Upper bound on ancestor walks to prevent unbounded traversal.
pub const MAX_DAG_TRAVERSAL_NODES: usize = 100_000;

pub(super) const NO_PARENT_IDX: u32 = u32::MAX;

#[derive(Debug, Clone)]
struct DagSlot {
    node: DagNode,
    primary_parent_idx: u32,
}

/// Storage-independent content-addressed Node DAG with branch/head references.
#[derive(Debug, Default, Clone)]
pub struct InMemoryDag {
    slots: Vec<DagSlot>,
    index: NodeIdMap<u32>,
    refs: BTreeMap<(String, String), DagRef>,
}

impl InMemoryDag {
    /// Creates an empty in-memory DAG.
    #[must_use]
    pub fn new() -> Self {
        Self::default()
    }

    fn validate_parent_ref(&self, node: &DagNode, parent_id: &NodeId) -> BistreResult<u32> {
        let &parent_idx = self.index.get(parent_id).ok_or_else(|| {
            BistreError::with_detail(DiagnosticKey::StorageNotFound, "dag_parent_missing")
        })?;
        let parent = self.slots.get(parent_idx as usize).ok_or_else(|| {
            BistreError::with_detail(DiagnosticKey::StorageNotFound, "dag_parent_missing")
        })?;
        if parent.node.thread_id != node.thread_id {
            return Err(BistreError::new(DiagnosticKey::StorageParentThreadMismatch));
        }
        Ok(parent_idx)
    }

    fn validate_parents(&self, node: &DagNode) -> BistreResult<u32> {
        match node.parents.as_slice() {
            [] => Ok(NO_PARENT_IDX),
            [p0] => {
                if *p0 == node.id {
                    return Err(BistreError::with_detail(
                        DiagnosticKey::InvalidInput,
                        "dag_self_parent",
                    ));
                }
                self.validate_parent_ref(node, p0)
            }
            [p0, p1] => {
                if *p0 == node.id {
                    return Err(BistreError::with_detail(
                        DiagnosticKey::InvalidInput,
                        "dag_self_parent",
                    ));
                }
                let primary_idx = self.validate_parent_ref(node, p0)?;
                if *p1 == node.id {
                    return Err(BistreError::with_detail(
                        DiagnosticKey::InvalidInput,
                        "dag_self_parent",
                    ));
                }
                if p1 == p0 {
                    return Err(BistreError::with_detail(
                        DiagnosticKey::InvalidInput,
                        "dag_duplicate_parent",
                    ));
                }
                let _second = self.validate_parent_ref(node, p1)?;
                Ok(primary_idx)
            }
            parents => {
                let mut seen_parents = NodeIdSet::with_capacity_and_hasher(
                    parents.len(),
                    NodeIdBuildHasher::default(),
                );
                let mut primary_idx = NO_PARENT_IDX;
                for (pos, parent_id) in parents.iter().enumerate() {
                    if *parent_id == node.id {
                        return Err(BistreError::with_detail(
                            DiagnosticKey::InvalidInput,
                            "dag_self_parent",
                        ));
                    }
                    if !seen_parents.insert(*parent_id) {
                        return Err(BistreError::with_detail(
                            DiagnosticKey::InvalidInput,
                            "dag_duplicate_parent",
                        ));
                    }
                    let idx = self.validate_parent_ref(node, parent_id)?;
                    if pos == 0 {
                        primary_idx = idx;
                    }
                }
                Ok(primary_idx)
            }
        }
    }

    /// Inserts `node` after verifying its content-addressed [`NodeId`], parent existence,
    /// thread ownership, and acyclicity. Re-inserting an identical [`NodeId`] is an idempotent
    /// deduplicated no-op returning `Ok(false)`.
    pub fn insert(&mut self, node: DagNode) -> BistreResult<bool> {
        node.verify_id()?;
        self.insert_verified(node)
    }

    /// Inserts a [`DagNode`] whose content-addressed [`NodeId`] was already computed by trusted
    /// construction, enforcing deduplication, self/duplicate parent rejection, parent existence,
    /// and thread ownership without re-hashing the payload.
    pub fn insert_verified(&mut self, node: DagNode) -> BistreResult<bool> {
        let primary_parent_idx = self.validate_parents(&node)?;
        match self.index.entry(node.id) {
            Entry::Occupied(_) => Ok(false),
            Entry::Vacant(slot) => {
                let idx = u32::try_from(self.slots.len()).map_err(|_| {
                    BistreError::with_detail(DiagnosticKey::InvalidInput, "dag_traversal_limit")
                })?;
                if idx == NO_PARENT_IDX {
                    return Err(BistreError::with_detail(
                        DiagnosticKey::InvalidInput,
                        "dag_traversal_limit",
                    ));
                }
                self.slots.push(DagSlot {
                    node,
                    primary_parent_idx,
                });
                slot.insert(idx);
                Ok(true)
            }
        }
    }

    /// Returns a node by its content-addressed [`NodeId`].
    #[must_use]
    pub fn get(&self, id: &NodeId) -> Option<&DagNode> {
        let &idx = self.index.get(id)?;
        self.slots.get(idx as usize).map(|s| &s.node)
    }

    #[inline]
    pub(super) fn get_slot_index(&self, id: &NodeId) -> Option<u32> {
        self.index.get(id).copied()
    }

    #[inline]
    pub(super) fn get_by_index(&self, idx: u32) -> Option<(&DagNode, u32)> {
        self.slots
            .get(idx as usize)
            .map(|s| (&s.node, s.primary_parent_idx))
    }

    /// Resolves a legacy silo ID (such as a `nodes.id` UUID) to its mirrored [`DagNode`].
    #[must_use]
    pub fn find_by_legacy_id(&self, thread_id: &str, legacy_id: &str) -> Option<&DagNode> {
        self.slots
            .iter()
            .map(|s| &s.node)
            .find(|n| n.thread_id == thread_id && n.payload.legacy_id() == Some(legacy_id))
    }

    /// Total number of unique content-addressed nodes in the DAG.
    #[must_use]
    pub fn len(&self) -> usize {
        self.slots.len()
    }

    /// Returns `true` when no nodes are stored.
    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.slots.is_empty()
    }

    /// Updates or creates a lightweight named head reference for `thread_id`.
    pub fn set_ref(
        &mut self,
        thread_id: String,
        ref_name: &str,
        head_node_id: NodeId,
        updated_at_ms: i64,
    ) -> BistreResult<DagRef> {
        let trimmed = ref_name.trim();
        if trimmed.is_empty() {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "empty_dag_ref_name",
            ));
        }
        let head = self.get(&head_node_id).ok_or_else(|| {
            BistreError::with_detail(DiagnosticKey::StorageNotFound, "dag_ref_target_missing")
        })?;
        if head.thread_id != thread_id {
            return Err(BistreError::new(DiagnosticKey::StorageParentThreadMismatch));
        }
        let dag_ref = DagRef {
            thread_id: thread_id.clone(),
            ref_name: trimmed.to_owned(),
            head_node_id,
            updated_at_ms,
        };
        self.refs
            .insert((thread_id, trimmed.to_owned()), dag_ref.clone());
        Ok(dag_ref)
    }

    pub(super) fn set_ref_in_place(
        &mut self,
        thread_id: &str,
        ref_name: &str,
        head_node_id: NodeId,
        updated_at_ms: i64,
    ) -> BistreResult<()> {
        let trimmed = ref_name.trim();
        if trimmed.is_empty() {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "empty_dag_ref_name",
            ));
        }
        let head = self.get(&head_node_id).ok_or_else(|| {
            BistreError::with_detail(DiagnosticKey::StorageNotFound, "dag_ref_target_missing")
        })?;
        if head.thread_id != thread_id {
            return Err(BistreError::new(DiagnosticKey::StorageParentThreadMismatch));
        }
        if let Some((_, existing)) = self
            .refs
            .iter_mut()
            .find(|((tid, rname), _)| tid == thread_id && rname == trimmed)
        {
            existing.head_node_id = head_node_id;
            existing.updated_at_ms = updated_at_ms;
            return Ok(());
        }
        let tid = thread_id.to_owned();
        let rname = trimmed.to_owned();
        self.refs.insert(
            (tid.clone(), rname.clone()),
            DagRef {
                thread_id: tid,
                ref_name: rname,
                head_node_id,
                updated_at_ms,
            },
        );
        Ok(())
    }

    /// Looks up a named head reference for `thread_id`.
    #[must_use]
    pub fn get_ref(&self, thread_id: &str, ref_name: &str) -> Option<&DagRef> {
        self.refs.get(&(thread_id.to_owned(), ref_name.to_owned()))
    }

    /// Lists all named head references belonging to `thread_id`.
    #[must_use]
    pub fn list_refs(&self, thread_id: &str) -> Vec<&DagRef> {
        self.refs
            .iter()
            .filter(|((tid, _), _)| tid == thread_id)
            .map(|(_, r)| r)
            .collect()
    }

    /// Walks the primary-parent chain (`parents[0]`) from `head` back to root, returning
    /// nodes in chronological (root-to-head) order.
    pub fn linear_branch(&self, head: &NodeId) -> BistreResult<Vec<&DagNode>> {
        let mut out = Vec::new();
        let max_nodes = self.slots.len().min(MAX_DAG_TRAVERSAL_NODES);
        let mut cursor = self
            .get_slot_index(head)
            .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
        while cursor != NO_PARENT_IDX {
            if out.len() >= max_nodes {
                let detail = if out.len() >= MAX_DAG_TRAVERSAL_NODES {
                    "dag_traversal_limit"
                } else {
                    "dag_cycle_detected"
                };
                return Err(BistreError::with_detail(
                    DiagnosticKey::InvalidInput,
                    detail,
                ));
            }
            let (node, next_idx) = self
                .get_by_index(cursor)
                .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
            out.push(node);
            cursor = next_idx;
        }
        out.reverse();
        Ok(out)
    }

    /// Collects all reachable ancestors of `head` (including `head`) in breadth-first order.
    pub fn ancestors(&self, head: &NodeId) -> BistreResult<Vec<&DagNode>> {
        let start = self
            .get(head)
            .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
        let mut out = Vec::new();
        let mut visited = NodeIdRefSet::default();
        let mut queue = VecDeque::new();
        visited.insert(&start.id);
        queue.push_back(start);
        while let Some(node) = queue.pop_front() {
            if out.len() >= MAX_DAG_TRAVERSAL_NODES {
                return Err(BistreError::with_detail(
                    DiagnosticKey::InvalidInput,
                    "dag_traversal_limit",
                ));
            }
            out.push(node);
            for pid in &node.parents {
                if let Some(parent) = self.get(pid)
                    && visited.insert(&parent.id)
                {
                    queue.push_back(parent);
                }
            }
        }
        Ok(out)
    }

    /// Finds the nearest common ancestor of two nodes (useful for branch folding and diffing).
    #[must_use]
    pub fn common_ancestor(&self, a: &NodeId, b: &NodeId) -> Option<NodeId> {
        let Ok(a_anc) = self.ancestors(a) else {
            return None;
        };
        let a_set: NodeIdRefSet<'_> = a_anc.into_iter().map(|n| &n.id).collect();
        let Ok(b_anc) = self.ancestors(b) else {
            return None;
        };
        b_anc
            .into_iter()
            .find(|n| a_set.contains(&n.id))
            .map(|n| n.id)
    }
}
