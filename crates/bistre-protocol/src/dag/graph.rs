//! Pure in-memory Node DAG graph traversal, cycle validation, branching, and head refs.

use std::collections::hash_map::Entry;
use std::collections::{BTreeMap, VecDeque};

use crate::{BistreError, BistreResult, DiagnosticKey};

use super::{
    DagNode, DagRef, NodeId, NodeIdBuildHasher, NodeIdMap, NodeIdRefSet, NodeIdSet, NodePayload,
};

/// Upper bound on ancestor walks to prevent unbounded traversal.
pub const MAX_DAG_TRAVERSAL_NODES: usize = 100_000;

pub(super) const NO_PARENT_IDX: u32 = u32::MAX;

#[derive(Debug, Clone, Copy)]
pub(super) struct SlotMeta {
    pub(super) primary_parent_idx: u32,
    pub(super) projected_parent_idx: u32,
    pub(super) folded_weight: u32,
}

#[inline]
fn slot_meta_for(node: &DagNode, primary_parent_idx: u32) -> SlotMeta {
    match &node.payload {
        NodePayload::BranchFold {
            folded_branch_head,
            folded_count,
            ..
        } => {
            let projected_parent_idx = if node.parents.first() == Some(folded_branch_head) {
                NO_PARENT_IDX
            } else {
                primary_parent_idx
            };
            SlotMeta {
                primary_parent_idx,
                projected_parent_idx,
                folded_weight: *folded_count,
            }
        }
        _ => SlotMeta {
            primary_parent_idx,
            projected_parent_idx: primary_parent_idx,
            folded_weight: 1,
        },
    }
}

/// Storage-independent content-addressed Node DAG with branch/head references.
#[derive(Debug, Default, Clone)]
pub struct InMemoryDag {
    nodes: Vec<DagNode>,
    meta: Vec<SlotMeta>,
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
        let parent = self.nodes.get(parent_idx as usize).ok_or_else(|| {
            BistreError::with_detail(DiagnosticKey::StorageNotFound, "dag_parent_missing")
        })?;
        if parent.thread_id != node.thread_id {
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

    fn push_slot_checked(
        &mut self,
        node: DagNode,
        primary_parent_idx: u32,
    ) -> BistreResult<(u32, bool)> {
        match self.index.entry(node.id) {
            Entry::Occupied(existing) => Ok((*existing.get(), false)),
            Entry::Vacant(slot) => {
                let idx = u32::try_from(self.nodes.len()).map_err(|_| {
                    BistreError::with_detail(DiagnosticKey::InvalidInput, "dag_traversal_limit")
                })?;
                if idx == NO_PARENT_IDX {
                    return Err(BistreError::with_detail(
                        DiagnosticKey::InvalidInput,
                        "dag_traversal_limit",
                    ));
                }
                let meta = slot_meta_for(&node, primary_parent_idx);
                self.nodes.push(node);
                self.meta.push(meta);
                slot.insert(idx);
                Ok((idx, true))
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
        let (_, inserted) = self.push_slot_checked(node, primary_parent_idx)?;
        Ok(inserted)
    }

    fn validate_parent_slot(
        &self,
        thread_id: &str,
        node_id: NodeId,
        slot_idx: u32,
        expected_id: NodeId,
    ) -> BistreResult<()> {
        if expected_id == node_id {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "dag_self_parent",
            ));
        }
        let parent = self.nodes.get(slot_idx as usize).ok_or_else(|| {
            BistreError::with_detail(DiagnosticKey::StorageNotFound, "dag_parent_missing")
        })?;
        if parent.id != expected_id {
            return Err(BistreError::with_detail(
                DiagnosticKey::StorageNotFound,
                "dag_parent_missing",
            ));
        }
        if parent.thread_id != thread_id {
            return Err(BistreError::new(DiagnosticKey::StorageParentThreadMismatch));
        }
        Ok(())
    }

    pub(super) fn insert_fold_node_with_known_parents(
        &mut self,
        node: DagNode,
        fold_ancestor_slot: Option<u32>,
        folded_head_slot: u32,
    ) -> BistreResult<u32> {
        let primary_parent_idx = match (node.parents.as_slice(), fold_ancestor_slot) {
            ([p0], None) => {
                self.validate_parent_slot(&node.thread_id, node.id, folded_head_slot, *p0)?;
                folded_head_slot
            }
            ([p0, p1], Some(anc_slot)) => {
                self.validate_parent_slot(&node.thread_id, node.id, anc_slot, *p0)?;
                if p1 == p0 {
                    return Err(BistreError::with_detail(
                        DiagnosticKey::InvalidInput,
                        "dag_duplicate_parent",
                    ));
                }
                self.validate_parent_slot(&node.thread_id, node.id, folded_head_slot, *p1)?;
                anc_slot
            }
            _ => self.validate_parents(&node)?,
        };
        let (idx, _) = self.push_slot_checked(node, primary_parent_idx)?;
        Ok(idx)
    }

    pub(super) fn insert_single_parent_at_slot(
        &mut self,
        node: DagNode,
        parent_slot_idx: u32,
        parent_id: NodeId,
    ) -> BistreResult<u32> {
        self.validate_parent_slot(&node.thread_id, node.id, parent_slot_idx, parent_id)?;
        let (idx, _) = self.push_slot_checked(node, parent_slot_idx)?;
        Ok(idx)
    }

    /// Returns a node by its content-addressed [`NodeId`].
    #[must_use]
    pub fn get(&self, id: &NodeId) -> Option<&DagNode> {
        let &idx = self.index.get(id)?;
        self.nodes.get(idx as usize)
    }

    #[inline]
    pub(super) fn get_slot_index(&self, id: &NodeId) -> Option<u32> {
        self.index.get(id).copied()
    }

    #[inline]
    pub(super) fn get_node_by_index(&self, idx: u32) -> Option<&DagNode> {
        self.nodes.get(idx as usize)
    }

    #[inline]
    pub(super) fn get_meta_by_index(&self, idx: u32) -> Option<SlotMeta> {
        self.meta.get(idx as usize).copied()
    }

    #[inline]
    pub(super) fn nodes_slice(&self) -> &[DagNode] {
        &self.nodes
    }

    #[inline]
    pub(super) fn meta_slice(&self) -> &[SlotMeta] {
        &self.meta
    }

    /// Resolves a legacy silo ID (such as a `nodes.id` UUID) to its mirrored [`DagNode`].
    #[must_use]
    pub fn find_by_legacy_id(&self, thread_id: &str, legacy_id: &str) -> Option<&DagNode> {
        self.nodes
            .iter()
            .find(|n| n.thread_id == thread_id && n.payload.legacy_id() == Some(legacy_id))
    }

    /// Total number of unique content-addressed nodes in the DAG.
    #[must_use]
    pub fn len(&self) -> usize {
        self.nodes.len()
    }

    /// Returns `true` when no nodes are stored.
    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.nodes.is_empty()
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

    pub(super) fn set_ref_at_known_slot(
        &mut self,
        thread_id: &str,
        ref_name: &str,
        head_slot_idx: u32,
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
        let head = self.nodes.get(head_slot_idx as usize).ok_or_else(|| {
            BistreError::with_detail(DiagnosticKey::StorageNotFound, "dag_ref_target_missing")
        })?;
        if head.id != head_node_id {
            return Err(BistreError::with_detail(
                DiagnosticKey::StorageNotFound,
                "dag_ref_target_missing",
            ));
        }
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
        let max_nodes = self.nodes.len().min(MAX_DAG_TRAVERSAL_NODES);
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
            let node = self
                .get_node_by_index(cursor)
                .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
            let meta = self
                .get_meta_by_index(cursor)
                .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
            out.push(node);
            cursor = meta.primary_parent_idx;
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
