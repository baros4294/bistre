//! Compact per-slot DAG metadata and pre-formatted summary lines for fast active-window walks.

use crate::NodeRole;

use super::super::encoding::is_clean_json_ascii;
use super::super::fold::default_dag_node_tokens;
use super::super::{DagNode, NodeId, NodeKind, NodePayload};

pub(in super::super) const NO_PARENT_IDX: u32 = u32::MAX;
const EMPTY_INDEX_ENTRY: u64 = u32::MAX as u64;
const SLOT_FLAG_TOOL_RESULT: u32 = 1 << 31;
const SLOT_FLAG_BRANCH_FOLD: u32 = 1 << 30;
pub(in super::super) const SLOT_TOKENS_MASK: u32 = (1 << 30) - 1;

#[inline]
fn node_id_bucket_hash(id: &NodeId) -> usize {
    let &[b0, b1, b2, b3, b4, b5, b6, b7, ..] = id.as_bytes();
    let raw = u64::from_ne_bytes([b0, b1, b2, b3, b4, b5, b6, b7]);
    #[expect(
        clippy::cast_possible_truncation,
        reason = "bucket index is masked to power-of-two table length"
    )]
    {
        raw as usize
    }
}

#[inline]
const fn node_id_tag(id: &NodeId) -> u32 {
    let &[_, _, _, _, _, _, _, _, b8, b9, b10, b11, ..] = id.as_bytes();
    u32::from_ne_bytes([b8, b9, b10, b11])
}

#[inline]
fn pack_index_entry(tag: u32, slot: u32) -> u64 {
    (u64::from(tag) << 32) | u64::from(slot)
}

#[inline]
const fn unpack_index_entry(entry: u64) -> (u32, u32) {
    #[expect(
        clippy::cast_possible_truncation,
        reason = "high and low 32-bit halves are explicitly separated"
    )]
    ((entry >> 32) as u32, entry as u32)
}

/// Compact 8-byte/entry open-addressed `NodeId -> slot_idx` index (5x smaller than
/// `HashMap<NodeId, u32>`), keeping 2,000-node DAG indices inside 32 KiB L1 data cache.
#[derive(Debug, Default, Clone)]
pub(super) struct SlotIndex {
    entries: Vec<u64>,
    len: usize,
}

impl SlotIndex {
    #[inline]
    pub(super) fn get(&self, id: &NodeId, nodes: &[DagNode]) -> Option<u32> {
        let cap = self.entries.len();
        if cap == 0 {
            return None;
        }
        let mask = cap - 1;
        let tag = node_id_tag(id);
        let mut pos = node_id_bucket_hash(id) & mask;
        for _ in 0..cap {
            let entry = *self.entries.get(pos)?;
            let (entry_tag, slot) = unpack_index_entry(entry);
            if slot == NO_PARENT_IDX {
                return None;
            }
            if entry_tag == tag && nodes.get(slot as usize).is_some_and(|n| n.id == *id) {
                return Some(slot);
            }
            pos = (pos + 1) & mask;
        }
        None
    }

    #[inline]
    pub(super) fn reserve(&mut self, additional: usize, nodes: &[DagNode]) {
        let needed = self.len.saturating_add(additional).saturating_mul(2);
        if needed > self.entries.len() {
            let new_cap = needed.max(16).next_power_of_two();
            self.rehash(new_cap, nodes);
        }
    }

    fn rehash(&mut self, new_cap: usize, nodes: &[DagNode]) {
        let mut new_entries = vec![EMPTY_INDEX_ENTRY; new_cap];
        let mask = new_cap - 1;
        for &entry in &self.entries {
            let (tag, slot) = unpack_index_entry(entry);
            if slot == NO_PARENT_IDX {
                continue;
            }
            let Some(node) = nodes.get(slot as usize) else {
                continue;
            };
            let mut pos = node_id_bucket_hash(&node.id) & mask;
            while let Some(dst) = new_entries.get_mut(pos) {
                if *dst == EMPTY_INDEX_ENTRY {
                    *dst = pack_index_entry(tag, slot);
                    break;
                }
                pos = (pos + 1) & mask;
            }
        }
        self.entries = new_entries;
    }

    pub(super) fn rebuild_from(&mut self, nodes: &[DagNode]) {
        self.entries.clear();
        self.len = 0;
        if nodes.is_empty() {
            return;
        }
        let cap = nodes.len().saturating_mul(2).max(16).next_power_of_two();
        self.entries.resize(cap, EMPTY_INDEX_ENTRY);
        let mask = cap - 1;
        for (slot_usize, node) in nodes.iter().enumerate() {
            let Ok(slot) = u32::try_from(slot_usize) else {
                break;
            };
            let tag = node_id_tag(&node.id);
            let mut pos = node_id_bucket_hash(&node.id) & mask;
            while let Some(dst) = self.entries.get_mut(pos) {
                if *dst == EMPTY_INDEX_ENTRY {
                    *dst = pack_index_entry(tag, slot);
                    self.len += 1;
                    break;
                }
                pos = (pos + 1) & mask;
            }
        }
    }

    /// Looks up `id`; if absent, inserts `new_slot` and returns `Ok(new_slot)`.
    /// If already present, returns `Err(existing_slot)` without modifying the table.
    #[inline]
    pub(super) fn insert_if_absent(
        &mut self,
        id: &NodeId,
        nodes: &[DagNode],
        new_slot: u32,
    ) -> Result<u32, u32> {
        if self.len.saturating_add(1).saturating_mul(2) > self.entries.len() {
            let new_cap = self
                .len
                .saturating_add(1)
                .saturating_mul(2)
                .max(16)
                .next_power_of_two();
            self.rehash(new_cap, nodes);
        }
        let cap = self.entries.len();
        let mask = cap - 1;
        let tag = node_id_tag(id);
        let mut pos = node_id_bucket_hash(id) & mask;
        for _ in 0..cap {
            let Some(entry_ref) = self.entries.get_mut(pos) else {
                break;
            };
            let (entry_tag, slot) = unpack_index_entry(*entry_ref);
            if slot == NO_PARENT_IDX {
                *entry_ref = pack_index_entry(tag, new_slot);
                self.len += 1;
                return Ok(new_slot);
            }
            if entry_tag == tag && nodes.get(slot as usize).is_some_and(|n| n.id == *id) {
                return Err(slot);
            }
            pos = (pos + 1) & mask;
        }
        Ok(new_slot)
    }
}

/// Pre-formatted 48-byte summary+JSON line for eligible `Message` nodes when `per_item == 32`.
///
/// `json_len < 2` marks non-eligible nodes (which fall back to `DagNode`). Otherwise
/// `json_line[..json_len]` holds `r"\n<role>: <29 clean JSON ASCII bytes>..."`, where
/// `json_line[0..2] == b"\\n"` and `json_line[2..json_len]` is clean JSON ASCII.
#[derive(Debug, Clone, Copy)]
pub(in super::super) struct SummaryLine32 {
    json_len: u8,
    json_line: [u8; 47],
}

impl SummaryLine32 {
    pub(in super::super) const EMPTY: Self = Self {
        json_len: 0,
        json_line: [0_u8; 47],
    };

    #[inline]
    pub(in super::super) fn from_message(role: NodeRole, content: &str) -> Self {
        let mut bytes = content.as_bytes();
        let mut start = 0_usize;
        while let Some(&b) = bytes.get(start) {
            if matches!(b, b' ' | 0x09..=0x0d) {
                start += 1;
            } else if b >= 0x80 {
                return Self::EMPTY;
            } else {
                break;
            }
        }
        let Some(after_start) = bytes.get(start..) else {
            return Self::EMPTY;
        };
        bytes = after_start;
        let mut end = bytes.len();
        while end > 0
            && bytes
                .get(end - 1)
                .is_some_and(|&b| matches!(b, b' ' | 0x09..=0x0d))
        {
            end -= 1;
        }
        if end <= 32
            || bytes.get(end - 1).is_some_and(|&b| b >= 0x80)
            || !bytes.get(..32).is_some_and(is_clean_json_ascii)
        {
            return Self::EMPTY;
        }
        let prefix: &[u8] = match role {
            NodeRole::System => br"\nsystem: ",
            NodeRole::User => br"\nuser: ",
            NodeRole::Assistant => br"\nassistant: ",
            NodeRole::Tool => br"\ntool: ",
            NodeRole::Unknown => br"\nunknown: ",
        };
        let Some(body) = bytes.get(..29) else {
            return Self::EMPTY;
        };
        let total = prefix.len() + 29 + 3;
        let mut json_line = [0_u8; 47];
        if let Some(dst) = json_line.get_mut(..prefix.len()) {
            dst.copy_from_slice(prefix);
        }
        if let Some(dst) = json_line.get_mut(prefix.len()..prefix.len() + 29) {
            dst.copy_from_slice(body);
        }
        if let Some(dst) = json_line.get_mut(prefix.len() + 29..total) {
            dst.copy_from_slice(b"...");
        }
        Self {
            json_len: u8::try_from(total).unwrap_or(0),
            json_line,
        }
    }

    #[inline]
    pub(in super::super) fn raw_parts(&self) -> Option<(usize, &[u8; 47])> {
        let len = usize::from(self.json_len);
        if len < 2 {
            None
        } else {
            Some((len, &self.json_line))
        }
    }
}

/// Compact 16-byte hot metadata per DAG slot (4 entries per 64-byte cache line).
///
/// Cold 32-byte payload digests live in a parallel `payload_digests` sidecar so active-window
/// walks and fold planning stay dense in L1 cache without chasing `Arc<NodePayload>`.
#[derive(Debug, Clone, Copy)]
pub(in super::super) struct SlotMeta {
    pub(in super::super) primary_parent_idx: u32,
    pub(in super::super) projected_parent_idx: u32,
    pub(in super::super) folded_weight: u32,
    tokens_and_flags: u32,
}

impl SlotMeta {
    #[inline]
    pub(in super::super) fn pack(
        primary_parent_idx: u32,
        projected_parent_idx: u32,
        folded_weight: u32,
        default_tokens: u64,
        is_tool_result: bool,
        is_branch_fold: bool,
    ) -> Self {
        let clamped_tokens = u32::try_from(default_tokens)
            .unwrap_or(SLOT_TOKENS_MASK)
            .min(SLOT_TOKENS_MASK);
        let mut flags = clamped_tokens;
        if is_tool_result {
            flags |= SLOT_FLAG_TOOL_RESULT;
        }
        if is_branch_fold {
            flags |= SLOT_FLAG_BRANCH_FOLD;
        }
        Self {
            primary_parent_idx,
            projected_parent_idx,
            folded_weight,
            tokens_and_flags: flags,
        }
    }

    #[inline]
    pub(in super::super) const fn is_tool_result(&self) -> bool {
        (self.tokens_and_flags & SLOT_FLAG_TOOL_RESULT) != 0
    }

    #[inline]
    pub(in super::super) const fn is_branch_fold(&self) -> bool {
        (self.tokens_and_flags & SLOT_FLAG_BRANCH_FOLD) != 0
    }

    #[inline]
    pub(in super::super) const fn raw_packed_tokens(&self) -> u32 {
        self.tokens_and_flags & SLOT_TOKENS_MASK
    }

    /// Returns the exact cached `default_dag_node_tokens` when it fits in 30 bits, or `None`
    /// if a giant node overflowed the inline counter and needs exact recomputation.
    #[inline]
    pub(in super::super) const fn default_tokens_exact(&self) -> Option<u64> {
        let raw = self.raw_packed_tokens();
        if raw < SLOT_TOKENS_MASK {
            Some(raw as u64)
        } else {
            None
        }
    }

    #[inline]
    pub(in super::super) const fn with_linear_parent(self, parent_slot_idx: u32) -> Self {
        Self {
            primary_parent_idx: parent_slot_idx,
            projected_parent_idx: parent_slot_idx,
            folded_weight: self.folded_weight,
            tokens_and_flags: self.tokens_and_flags,
        }
    }
}

#[inline]
pub(in super::super) fn slot_meta_and_summary_for(
    node: &DagNode,
    primary_parent_idx: u32,
) -> (SlotMeta, SummaryLine32) {
    let default_tokens = default_dag_node_tokens(node);
    if node.kind == NodeKind::BranchFold
        && let NodePayload::BranchFold {
            folded_branch_head,
            folded_count,
            ..
        } = node.payload.as_ref()
    {
        let projected_parent_idx = if node.parents.first() == Some(folded_branch_head) {
            NO_PARENT_IDX
        } else {
            primary_parent_idx
        };
        return (
            SlotMeta::pack(
                primary_parent_idx,
                projected_parent_idx,
                *folded_count,
                default_tokens,
                false,
                true,
            ),
            SummaryLine32::EMPTY,
        );
    }
    let (is_tool_result, summary_line) = match node.payload.as_ref() {
        NodePayload::Message { role, content, .. } => (
            *role == NodeRole::Tool,
            SummaryLine32::from_message(*role, content),
        ),
        _ => (false, SummaryLine32::EMPTY),
    };
    (
        SlotMeta::pack(
            primary_parent_idx,
            primary_parent_idx,
            1,
            default_tokens,
            is_tool_result,
            false,
        ),
        summary_line,
    )
}
