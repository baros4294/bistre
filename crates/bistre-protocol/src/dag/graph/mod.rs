//! Pure in-memory Node DAG graph traversal, cycle validation, branching, and head refs.

mod refs;
mod slot;

use std::collections::VecDeque;
use std::sync::Arc;

use crate::{BistreError, BistreResult, DiagnosticKey};

use super::encoding::{compute_node_id_from_digest, compute_payload_digest};
use super::{DagNode, NodeId, NodeIdBuildHasher, NodeIdRefSet, NodeIdSet};
use refs::ThreadRefsMap;
use slot::SlotIndex;
pub(super) use slot::{
    NO_PARENT_IDX, SLOT_TOKENS_MASK, SlotMeta, SummaryLine32, slot_meta_and_summary_for,
};

/// Upper bound on ancestor walks to prevent unbounded traversal.
pub const MAX_DAG_TRAVERSAL_NODES: usize = 100_000;

/// Storage-independent content-addressed Node DAG with branch/head references.
#[derive(Debug, Default, Clone)]
pub struct InMemoryDag {
    nodes: Vec<DagNode>,
    meta: Vec<SlotMeta>,
    summary_lines: Vec<SummaryLine32>,
    payload_digests: Vec<[u8; 32]>,
    index: SlotIndex,
    refs: ThreadRefsMap,
}

impl InMemoryDag {
    /// Creates an empty in-memory DAG.
    #[must_use]
    pub fn new() -> Self {
        Self::default()
    }

    fn validate_parent_ref(&self, node: &DagNode, parent_id: &NodeId) -> BistreResult<u32> {
        let parent_idx = self.index.get(parent_id, &self.nodes).ok_or_else(|| {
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

    #[inline]
    fn push_slot_with_meta(
        &mut self,
        node: DagNode,
        meta: SlotMeta,
        summary_line: SummaryLine32,
        payload_digest: [u8; 32],
    ) -> BistreResult<(u32, bool)> {
        let next_idx = u32::try_from(self.nodes.len()).map_err(|_| {
            BistreError::with_detail(DiagnosticKey::InvalidInput, "dag_traversal_limit")
        })?;
        if next_idx == NO_PARENT_IDX {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "dag_traversal_limit",
            ));
        }
        match self.index.insert_if_absent(&node.id, &self.nodes, next_idx) {
            Err(existing) => Ok((existing, false)),
            Ok(idx) => {
                self.nodes.push(node);
                self.meta.push(meta);
                self.summary_lines.push(summary_line);
                self.payload_digests.push(payload_digest);
                Ok((idx, true))
            }
        }
    }

    /// Inserts `node` after verifying its content-addressed [`NodeId`], parent existence,
    /// thread ownership, and acyclicity. Re-inserting an identical [`NodeId`] is an idempotent
    /// deduplicated no-op returning `Ok(false)`.
    pub fn insert(&mut self, node: DagNode) -> BistreResult<bool> {
        if node.kind != node.payload.kind() {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "dag_kind_mismatch",
            ));
        }
        let payload_digest = compute_payload_digest(&node.payload)?;
        let expected =
            compute_node_id_from_digest(&node.thread_id, node.kind, &node.parents, &payload_digest);
        if node.id != expected {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "dag_node_id_mismatch",
            ));
        }
        let primary_parent_idx = self.validate_parents(&node)?;
        let (meta, summary_line) = slot_meta_and_summary_for(&node, primary_parent_idx);
        let (_, inserted) = self.push_slot_with_meta(node, meta, summary_line, payload_digest)?;
        Ok(inserted)
    }

    /// Inserts a [`DagNode`] whose content-addressed [`NodeId`] was already computed by trusted
    /// construction, enforcing deduplication, self/duplicate parent rejection, parent existence,
    /// and thread ownership without re-verifying the header digest.
    pub fn insert_verified(&mut self, node: DagNode) -> BistreResult<bool> {
        let primary_parent_idx = self.validate_parents(&node)?;
        let payload_digest = compute_payload_digest(&node.payload)?;
        let (meta, summary_line) = slot_meta_and_summary_for(&node, primary_parent_idx);
        let (_, inserted) = self.push_slot_with_meta(node, meta, summary_line, payload_digest)?;
        Ok(inserted)
    }

    #[inline]
    pub(super) fn reserve_additional(&mut self, additional: usize) {
        self.nodes.reserve(additional);
        self.meta.reserve(additional);
        self.summary_lines.reserve(additional);
        self.payload_digests.reserve(additional);
        self.index.reserve(additional, &self.nodes);
    }

    fn validate_parent_slot(
        &self,
        thread_id: &Arc<str>,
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
        if !Arc::ptr_eq(&parent.thread_id, thread_id)
            && parent.thread_id.as_ref() != thread_id.as_ref()
        {
            return Err(BistreError::new(DiagnosticKey::StorageParentThreadMismatch));
        }
        Ok(())
    }

    #[inline]
    pub(super) fn insert_fold_node_with_known_parents(
        &mut self,
        node: DagNode,
        fold_ancestor_slot: Option<u32>,
        folded_head_slot: u32,
        folded_count: u32,
        default_tokens: u64,
        payload_digest: [u8; 32],
    ) -> BistreResult<u32> {
        let (primary_parent_idx, projected_parent_idx) =
            match (node.parents.as_slice(), fold_ancestor_slot) {
                ([p0], None) => {
                    self.validate_parent_slot(&node.thread_id, node.id, folded_head_slot, *p0)?;
                    (folded_head_slot, NO_PARENT_IDX)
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
                    (anc_slot, anc_slot)
                }
                _ => {
                    let primary = self.validate_parents(&node)?;
                    let (meta, summary_line) = slot_meta_and_summary_for(&node, primary);
                    let (idx, _) =
                        self.push_slot_with_meta(node, meta, summary_line, payload_digest)?;
                    return Ok(idx);
                }
            };
        let meta = SlotMeta::pack(
            primary_parent_idx,
            projected_parent_idx,
            folded_count,
            default_tokens,
            false,
            true,
        );
        let (idx, _) =
            self.push_slot_with_meta(node, meta, SummaryLine32::EMPTY, payload_digest)?;
        Ok(idx)
    }

    #[inline]
    pub(super) fn reanchor_kept_slot(
        &mut self,
        kept_slot: u32,
        parent_slot_idx: u32,
        parent_id: NodeId,
        thread_id: &Arc<str>,
        buf: &mut Vec<u8>,
        thread_prefix_len: usize,
        cached_kind: &mut Option<(super::NodeKind, usize)>,
    ) -> BistreResult<(u32, NodeId, NodeId)> {
        let idx = kept_slot as usize;
        let old = self
            .nodes
            .get(idx)
            .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
        let old_meta = *self
            .meta
            .get(idx)
            .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
        let payload_digest = *self
            .payload_digests
            .get(idx)
            .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
        let old_id = old.id;
        let kind = old.kind;
        let ts = old.created_at_ms;
        let kind_prefix_len = match *cached_kind {
            Some((prev_kind, len)) if prev_kind == kind => len,
            _ => {
                let len =
                    super::encoding::write_single_parent_kind_prefix(buf, thread_prefix_len, kind);
                *cached_kind = Some((kind, len));
                len
            }
        };
        let new_id = super::encoding::compute_single_parent_node_id_with_kind_prefix(
            buf,
            kind_prefix_len,
            &parent_id,
            &payload_digest,
        );
        if parent_id == new_id {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "dag_self_parent",
            ));
        }
        let new_idx = u32::try_from(self.nodes.len()).map_err(|_| {
            BistreError::with_detail(DiagnosticKey::InvalidInput, "dag_traversal_limit")
        })?;
        if new_idx == NO_PARENT_IDX {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "dag_traversal_limit",
            ));
        }
        match self.index.insert_if_absent(&new_id, &self.nodes, new_idx) {
            Err(existing) => Ok((existing, old_id, new_id)),
            Ok(inserted_idx) => {
                let payload = self
                    .nodes
                    .get(idx)
                    .map(|n| Arc::clone(&n.payload))
                    .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
                let old_summary_line = self
                    .summary_lines
                    .get(idx)
                    .copied()
                    .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
                let node = DagNode {
                    id: new_id,
                    thread_id: Arc::clone(thread_id),
                    parents: super::NodeParents::one(parent_id),
                    kind,
                    payload,
                    created_at_ms: ts,
                };
                let (meta, summary_line) = if old_meta.is_branch_fold() {
                    slot_meta_and_summary_for(&node, parent_slot_idx)
                } else {
                    (
                        old_meta.with_linear_parent(parent_slot_idx),
                        old_summary_line,
                    )
                };
                self.nodes.push(node);
                self.meta.push(meta);
                self.summary_lines.push(summary_line);
                self.payload_digests.push(payload_digest);
                Ok((inserted_idx, old_id, new_id))
            }
        }
    }

    /// Returns a node by its content-addressed [`NodeId`].
    #[must_use]
    pub fn get(&self, id: &NodeId) -> Option<&DagNode> {
        let idx = self.get_slot_index(id)?;
        self.nodes.get(idx as usize)
    }

    #[inline]
    pub(super) fn get_slot_index(&self, id: &NodeId) -> Option<u32> {
        if let Some(last) = self.nodes.last()
            && last.id == *id
            && let Ok(idx) = u32::try_from(self.nodes.len() - 1)
        {
            return Some(idx);
        }
        self.index.get(id, &self.nodes)
    }

    #[inline]
    pub(super) fn get_node_by_index(&self, idx: u32) -> Option<&DagNode> {
        self.nodes.get(idx as usize)
    }

    #[inline]
    pub(super) fn get_meta_ref_by_index(&self, idx: u32) -> Option<&SlotMeta> {
        self.meta.get(idx as usize)
    }

    #[inline]
    pub(super) fn nodes_slice(&self) -> &[DagNode] {
        &self.nodes
    }

    #[inline]
    pub(super) fn meta_slice(&self) -> &[SlotMeta] {
        &self.meta
    }

    #[inline]
    pub(super) fn summary_lines_slice(&self) -> &[SummaryLine32] {
        &self.summary_lines
    }

    /// Resolves a legacy silo ID (such as a `nodes.id` UUID) to its mirrored [`DagNode`].
    #[must_use]
    pub fn find_by_legacy_id(&self, thread_id: &str, legacy_id: &str) -> Option<&DagNode> {
        self.nodes
            .iter()
            .find(|n| n.thread_id.as_ref() == thread_id && n.payload.legacy_id() == Some(legacy_id))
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
                .get_meta_ref_by_index(cursor)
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
