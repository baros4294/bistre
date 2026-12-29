//! Pure active context projection, lossless branch unfolding, and legacy record projection
//! over the Content-Addressed Node DAG.

use std::cell::RefCell;

use crate::{BistreError, BistreResult, DiagnosticKey, NodeRecord, NodeRole};

use super::graph::{MAX_DAG_TRAVERSAL_NODES, NO_PARENT_IDX};
use super::{DagNode, InMemoryDag, NodeId, NodeIdRefSet, NodePayload};

const MAX_PREALLOC_PROJECTION: usize = 32;
const INLINE_PROJECTED_CAP: usize = 16;
pub(super) const INLINE_ACTIVE_CAP: usize = 80;

/// Chronological (root-to-head) slot indices representing a projected active DAG context window.
///
/// Stores up to 32 slot indices inline without heap allocation so fused fold-and-project emits
/// the active context directly without re-walking `projected_parent_idx` or allocating a `Vec`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProjectedSlots {
    inline: [u32; INLINE_PROJECTED_CAP],
    inline_len: usize,
    overflow: Vec<u32>,
}

impl ProjectedSlots {
    #[must_use]
    #[inline]
    pub(super) fn new() -> Self {
        Self {
            inline: [0_u32; INLINE_PROJECTED_CAP],
            inline_len: 0,
            overflow: Vec::new(),
        }
    }

    #[must_use]
    #[inline]
    pub(super) fn from_slice(slots: &[u32]) -> Self {
        let mut out = Self::new();
        out.extend_from_slice(slots);
        out
    }

    #[inline]
    pub(super) fn push(&mut self, slot: u32) {
        if self.overflow.is_empty() {
            if let Some(dst) = self.inline.get_mut(self.inline_len) {
                *dst = slot;
                self.inline_len += 1;
                return;
            }
            let mut overflow = Vec::with_capacity(INLINE_PROJECTED_CAP.saturating_mul(2));
            overflow.extend_from_slice(&self.inline);
            overflow.push(slot);
            self.inline_len = 0;
            self.overflow = overflow;
        } else {
            self.overflow.push(slot);
        }
    }

    #[inline]
    pub(super) fn extend_from_slice(&mut self, slots: &[u32]) {
        if self.overflow.is_empty()
            && self.inline_len.saturating_add(slots.len()) <= INLINE_PROJECTED_CAP
        {
            if let Some(dst) = self
                .inline
                .get_mut(self.inline_len..self.inline_len + slots.len())
            {
                dst.copy_from_slice(slots);
                self.inline_len += slots.len();
            }
            return;
        }
        if self.overflow.is_empty() {
            let mut overflow = Vec::with_capacity(
                self.inline_len
                    .saturating_add(slots.len())
                    .max(INLINE_PROJECTED_CAP),
            );
            if let Some(existing) = self.inline.get(..self.inline_len) {
                overflow.extend_from_slice(existing);
            }
            self.inline_len = 0;
            self.overflow = overflow;
        }
        self.overflow.extend_from_slice(slots);
    }

    /// Returns the projected slot indices in chronological (root-to-head) order.
    #[must_use]
    #[inline]
    pub fn as_slots(&self) -> &[u32] {
        if self.overflow.is_empty() {
            self.inline.get(..self.inline_len).unwrap_or_default()
        } else {
            self.overflow.as_slice()
        }
    }

    /// Number of projected active nodes.
    #[must_use]
    #[inline]
    pub fn len(&self) -> usize {
        self.as_slots().len()
    }

    /// Returns `true` when the projected window is empty.
    #[must_use]
    #[inline]
    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }

    /// Resolves the node at chronological position `index` directly from `dag` in O(1).
    #[must_use]
    #[inline]
    pub fn get<'a>(&self, dag: &'a InMemoryDag, index: usize) -> Option<&'a DagNode> {
        let &slot = self.as_slots().get(index)?;
        dag.get_node_by_index(slot)
    }

    /// Resolves the first projected active node directly from `dag` in O(1).
    #[must_use]
    #[inline]
    pub fn first<'a>(&self, dag: &'a InMemoryDag) -> Option<&'a DagNode> {
        self.get(dag, 0)
    }

    /// Resolves the last projected active node directly from `dag` in O(1).
    #[must_use]
    #[inline]
    pub fn last<'a>(&self, dag: &'a InMemoryDag) -> Option<&'a DagNode> {
        let &slot = self.as_slots().last()?;
        dag.get_node_by_index(slot)
    }

    /// Resolves all projected active nodes into caller-provided scratch buffer `out` without
    /// re-walking the graph.
    #[inline]
    pub fn project_into<'a>(&self, dag: &'a InMemoryDag, out: &mut Vec<&'a DagNode>) {
        out.clear();
        let slots = self.as_slots();
        out.reserve(slots.len());
        let nodes_slice = dag.nodes_slice();
        for &slot in slots {
            if let Some(node) = nodes_slice.get(slot as usize) {
                out.push(node);
            }
        }
    }
}

const MAX_RETAINED_ACTIVE_OVERFLOW_CAP: usize = 1_024;

thread_local! {
    static ACTIVE_SLOTS_SCRATCH: RefCell<ActiveSlots> = RefCell::new(ActiveSlots::new());
}

pub(super) fn with_active_slots_scratch<R>(f: impl FnOnce(&mut ActiveSlots) -> R) -> R {
    ACTIVE_SLOTS_SCRATCH.with(|cell| {
        if let Ok(mut slots) = cell.try_borrow_mut() {
            let res = f(&mut slots);
            if slots.overflow_slots.capacity() > MAX_RETAINED_ACTIVE_OVERFLOW_CAP {
                slots.overflow_slots = Vec::new();
            }
            res
        } else {
            let mut slots = ActiveSlots::new();
            f(&mut slots)
        }
    })
}

pub(super) struct ActiveSlots {
    inline_slots: [u32; INLINE_ACTIVE_CAP],
    inline_start: usize,
    overflow_slots: Vec<u32>,
    total_folded_weight: u32,
    total_default_tokens: Option<u64>,
}

impl ActiveSlots {
    #[inline]
    pub(super) fn new() -> Self {
        Self {
            inline_slots: [0_u32; INLINE_ACTIVE_CAP],
            inline_start: INLINE_ACTIVE_CAP,
            overflow_slots: Vec::new(),
            total_folded_weight: 0,
            total_default_tokens: Some(0),
        }
    }

    #[inline]
    pub(super) fn as_slots(&self) -> &[u32] {
        if self.overflow_slots.is_empty() {
            self.inline_slots
                .get(self.inline_start..)
                .unwrap_or_default()
        } else {
            self.overflow_slots.as_slice()
        }
    }

    #[inline]
    pub(super) const fn total_folded_weight(&self) -> u32 {
        self.total_folded_weight
    }

    #[inline]
    pub(super) const fn total_default_tokens(&self) -> Option<u64> {
        self.total_default_tokens
    }

    pub(super) fn resolve_nodes<'a>(&self, dag: &'a InMemoryDag) -> Vec<&'a DagNode> {
        let slots = self.as_slots();
        let nodes_slice = dag.nodes_slice();
        let mut out = Vec::with_capacity(slots.len());
        for &slot in slots {
            if let Some(node) = nodes_slice.get(slot as usize) {
                out.push(node);
            }
        }
        out
    }
}

#[inline]
pub(super) fn project_folded_active_slots_into(
    dag: &InMemoryDag,
    head: &NodeId,
    out: &mut ActiveSlots,
) -> BistreResult<()> {
    let meta_slice = dag.meta_slice();
    let max_nodes = meta_slice.len().min(MAX_DAG_TRAVERSAL_NODES);
    let head_slot = dag
        .get_slot_index(head)
        .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
    let mut pos = INLINE_ACTIVE_CAP;
    let mut cursor = head_slot;
    let mut total_folded_weight = 0_u32;
    let mut total_tokens = 0_u64;
    let mut tokens_overflowed = false;

    while cursor != NO_PARENT_IDX {
        if pos == 0 {
            let total_default_tokens = (!tokens_overflowed).then_some(total_tokens);
            let (overflow_slots, total_weight, total_tokens_opt) =
                project_folded_active_slots_spill(
                    meta_slice,
                    &out.inline_slots,
                    cursor,
                    max_nodes,
                    total_folded_weight,
                    total_default_tokens,
                )?;
            out.inline_start = INLINE_ACTIVE_CAP;
            out.overflow_slots = overflow_slots;
            out.total_folded_weight = total_weight;
            out.total_default_tokens = total_tokens_opt;
            return Ok(());
        }
        let meta = meta_slice
            .get(cursor as usize)
            .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
        pos -= 1;
        if let Some(idx_ref) = out.inline_slots.get_mut(pos) {
            *idx_ref = cursor;
        }
        total_folded_weight = total_folded_weight.saturating_add(meta.folded_weight);
        let raw_tok = meta.raw_packed_tokens();
        total_tokens = total_tokens.saturating_add(u64::from(raw_tok));
        tokens_overflowed |= raw_tok == super::graph::SLOT_TOKENS_MASK;
        cursor = meta.projected_parent_idx;
    }

    out.inline_start = pos;
    out.overflow_slots.clear();
    out.total_folded_weight = total_folded_weight;
    out.total_default_tokens = (!tokens_overflowed).then_some(total_tokens);
    Ok(())
}

fn project_folded_active_slots_spill(
    meta_slice: &[super::graph::SlotMeta],
    inline_slots: &[u32; INLINE_ACTIVE_CAP],
    mut cursor: u32,
    max_nodes: usize,
    mut total_folded_weight: u32,
    mut total_default_tokens: Option<u64>,
) -> BistreResult<(Vec<u32>, u32, Option<u64>)> {
    let mut slots = Vec::with_capacity(INLINE_ACTIVE_CAP.saturating_mul(2));
    slots.extend(inline_slots.iter().rev().copied());

    while cursor != NO_PARENT_IDX {
        if slots.len() >= max_nodes {
            let detail = if slots.len() >= MAX_DAG_TRAVERSAL_NODES {
                "dag_traversal_limit"
            } else {
                "dag_cycle_detected"
            };
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                detail,
            ));
        }
        let meta = meta_slice
            .get(cursor as usize)
            .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
        slots.push(cursor);
        total_folded_weight = total_folded_weight.saturating_add(meta.folded_weight);
        if let Some(acc) = total_default_tokens {
            total_default_tokens = meta.default_tokens_exact().map(|t| acc.saturating_add(t));
        }
        cursor = meta.projected_parent_idx;
    }
    slots.reverse();
    Ok((slots, total_folded_weight, total_default_tokens))
}

/// Projects the active context window ending at `head` in chronological (root-to-head) order
/// into caller-provided scratch buffer `out`.
pub fn project_folded_context_into<'a>(
    dag: &'a InMemoryDag,
    head: &NodeId,
    out: &mut Vec<&'a DagNode>,
) -> BistreResult<()> {
    out.clear();
    let nodes_slice = dag.nodes_slice();
    let meta_slice = dag.meta_slice();
    let max_nodes = nodes_slice.len().min(MAX_DAG_TRAVERSAL_NODES);
    let mut cursor = dag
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
        let idx = cursor as usize;
        let meta = meta_slice
            .get(idx)
            .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
        let node = nodes_slice
            .get(idx)
            .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
        out.push(node);
        cursor = meta.projected_parent_idx;
    }
    out.reverse();
    Ok(())
}

/// Projects the active context window ending at `head` in chronological (root-to-head) order.
///
/// Follows primary-parent links (`parents[0]`). When a `NodePayload::BranchFold` node is
/// encountered:
/// - If `parents[0] == folded_branch_head` (root fold), traversal stops at the fold node.
/// - Otherwise `parents[0]` is the preserved `fold_ancestor` (e.g. pinned prefix) and traversal
///   continues through it while skipping the folded branch behind `folded_branch_head`.
pub fn project_folded_context<'a>(
    dag: &'a InMemoryDag,
    head: &NodeId,
) -> BistreResult<Vec<&'a DagNode>> {
    let mut out = Vec::with_capacity(dag.len().min(MAX_PREALLOC_PROJECTION));
    project_folded_context_into(dag, head, &mut out)?;
    Ok(out)
}

/// Losslessly replays the full unfolded history ending at `head` in chronological order.
///
/// Every `NodePayload::BranchFold` node is expanded via its `folded_branch_head` back to its
/// `fold_ancestor`, iteratively handling nested folds without recursion stack growth.
pub fn unfold_branch<'a>(dag: &'a InMemoryDag, head: &NodeId) -> BistreResult<Vec<&'a DagNode>> {
    unfold_branch_until(dag, head, None)
}

/// Losslessly replays the unfolded history ending at `head` in chronological order, stopping
/// before `stop_at` (exclusive) when provided.
///
/// Every `NodePayload::BranchFold` node encountered along the span is expanded via its
/// `folded_branch_head` back to its `fold_ancestor`, iteratively handling nested folds without
/// recursion stack growth.
pub fn unfold_branch_until<'a>(
    dag: &'a InMemoryDag,
    head: &NodeId,
    stop_at: Option<&NodeId>,
) -> BistreResult<Vec<&'a DagNode>> {
    let mut out = Vec::new();
    let mut visited = NodeIdRefSet::default();
    let mut stack: Vec<(&NodeId, Option<&NodeId>)> = vec![(head, stop_at)];
    while let Some((mut cursor, stop_at)) = stack.pop() {
        while Some(cursor) != stop_at {
            if out.len() >= MAX_DAG_TRAVERSAL_NODES {
                return Err(BistreError::with_detail(
                    DiagnosticKey::InvalidInput,
                    "dag_traversal_limit",
                ));
            }
            if !visited.insert(cursor) {
                return Err(BistreError::with_detail(
                    DiagnosticKey::InvalidInput,
                    "dag_cycle_detected",
                ));
            }
            let node = dag
                .get(cursor)
                .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
            if let NodePayload::BranchFold {
                folded_branch_head, ..
            } = node.payload.as_ref()
            {
                let fold_stop = node.parents.first().filter(|p| *p != folded_branch_head);
                if let Some(anc) = fold_stop
                    && Some(anc) != stop_at
                {
                    stack.push((anc, stop_at));
                }
                stack.push((folded_branch_head, fold_stop.or(stop_at)));
                break;
            }
            out.push(node);
            match node.parents.first() {
                Some(parent) => cursor = parent,
                None => break,
            }
        }
    }
    out.reverse();
    Ok(out)
}

/// Projects a [`DagNode`] (`Message` or `BranchFold`) into a [`NodeRecord`] for prompt assembly.
#[must_use]
pub fn dag_node_to_record(node: &DagNode, parent_id: Option<String>) -> Option<NodeRecord> {
    let node_id_hex = node.id.to_hex();
    match node.payload.as_ref() {
        NodePayload::Message {
            role,
            content,
            provider_meta_json,
            ..
        } => Some(NodeRecord {
            id: node_id_hex.as_str().to_owned(),
            thread_id: node.thread_id.as_ref().to_owned(),
            parent_id,
            role: *role,
            content: content.clone(),
            provider_meta_json: provider_meta_json.clone(),
            created_at_ms: node.created_at_ms,
        }),
        NodePayload::BranchFold {
            summary,
            folded_branch_head,
            folded_count,
        } => {
            let folded_hex = folded_branch_head.to_hex();
            let meta = format!(
                r#"{{"branch_fold":true,"dag_fold_node_id":"{node_id_hex}","folded_branch_head":"{folded_hex}","folded_count":{folded_count},"reversible":true}}"#,
            );
            Some(NodeRecord {
                id: node_id_hex.as_str().to_owned(),
                thread_id: node.thread_id.as_ref().to_owned(),
                parent_id,
                role: NodeRole::System,
                content: summary.clone(),
                provider_meta_json: Some(meta),
                created_at_ms: node.created_at_ms,
            })
        }
        _ => None,
    }
}

/// Converts a projected sequence of [`DagNode`]s into linear [`NodeRecord`]s with parent links.
#[must_use]
pub fn project_dag_nodes_to_records(nodes: &[&DagNode]) -> Vec<NodeRecord> {
    let mut out: Vec<NodeRecord> = Vec::with_capacity(nodes.len());
    for node in nodes {
        let parent_id = out.last().map(|r| r.id.clone());
        if let Some(rec) = dag_node_to_record(node, parent_id) {
            out.push(rec);
        }
    }
    out
}

/// Projects active context records from `dag` at `ref_name` (such as `"main"`), returning
/// `Ok(None)` when no ref exists for `thread_id`.
pub fn project_dag_ref_records(
    dag: &InMemoryDag,
    thread_id: &str,
    ref_name: &str,
) -> BistreResult<Option<Vec<NodeRecord>>> {
    let Some(dag_ref) = dag.get_ref(thread_id, ref_name) else {
        return Ok(None);
    };
    let projected = project_folded_context(dag, &dag_ref.head_node_id)?;
    Ok(Some(project_dag_nodes_to_records(&projected)))
}
