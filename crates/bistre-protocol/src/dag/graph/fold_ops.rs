//! Fast-path branch-fold slot insertion and kept-slot reanchoring for
//! [`InMemoryDag`](super::InMemoryDag).

use std::sync::Arc;

use crate::{BistreError, BistreResult, DiagnosticKey};

use super::super::encoding::{
    compute_single_parent_node_id_with_kind_prefix, write_single_parent_kind_prefix,
};
use super::super::{DagNode, NodeId, NodeKind, NodeParents};
use super::{InMemoryDag, NO_PARENT_IDX, SlotMeta, SummaryLine32, slot_meta_and_summary_for};

impl InMemoryDag {
    #[inline]
    pub(in super::super) fn reserve_additional(&mut self, additional: usize) {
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
    pub(in super::super) fn insert_fold_node_with_known_parents(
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
    pub(in super::super) fn reanchor_kept_slot(
        &mut self,
        kept_slot: u32,
        parent_slot_idx: u32,
        parent_id: NodeId,
        thread_id: &Arc<str>,
        buf: &mut Vec<u8>,
        thread_prefix_len: usize,
        cached_kind: &mut Option<(NodeKind, usize)>,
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
                let len = write_single_parent_kind_prefix(buf, thread_prefix_len, kind);
                *cached_kind = Some((kind, len));
                len
            }
        };
        let new_id = compute_single_parent_node_id_with_kind_prefix(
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
                    parents: NodeParents::one(parent_id),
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
}
