//! Incremental, persistent [`CompactionFrontier`] over `Arc<NodeRecord>` slices.
//!
//! Keeps frozen compacted prefix nodes immutable behind `Arc<NodeRecord>` handles, advances
//! `ReadIndex` and marginal break-even checks only over newly frozen tool-output quantums,
//! tracks running token totals in O(1) per appended node, and persists lightweight checkpoint
//! metadata in SQLite `kv_meta` keyed by `(thread_id, branch_head_id, policy_hash)`.

use std::sync::Arc;

use bistre_protocol::compaction::{PersistedCompactionFrontier, trailing_unread_tool_count};
use bistre_protocol::{BistreResult, NodeRecord, NodeRole};
use bistre_storage::{COMPACTION_FRONTIER_KV_PREFIX, StorageHandle};

use super::tool_break_even::{
    compact_single_tool_node_arc, replayed_meta_tokens_from_parsed, tool_compaction_breaks_even,
};
use super::tool_compaction::{
    ReadIndex, TOOL_COMPACTION_LOCAL_QUANTUM, TOOL_COMPACTION_STEP_QUANTUM,
};
use crate::context::parsed_history::parse_turn_wire_meta_streaming;
use crate::replay_policy::ParsedTurnWireMeta;
use crate::tokenizer::count_node_tokens;

/// Incremental compaction frontier maintaining frozen `Arc<NodeRecord>` prefix handles,
/// parsed wire metadata, incremental `ReadIndex`, and running token/suffix totals.
#[derive(Debug, Default)]
pub struct CompactionFrontier {
    nodes: Vec<Arc<NodeRecord>>,
    metas: Vec<ParsedTurnWireMeta>,
    node_tokens: Vec<u64>,
    node_meta_tokens: Vec<u64>,
    total_tokens: u64,
    tail_content_chars: usize,
    tail_meta_tokens: u64,
    tool_positions: Vec<usize>,
    last_assistant_idx: Option<usize>,
    compact_upto_idx: Option<usize>,
    reads: ReadIndex,
    latest_summary_id: Option<String>,
    branch_head_id: Option<String>,
    policy_hash: u64,
}

impl CompactionFrontier {
    /// Creates an empty frontier bound to `policy_hash`.
    #[must_use]
    pub fn new(policy_hash: u64) -> Self {
        Self {
            policy_hash,
            ..Self::default()
        }
    }

    pub(super) fn from_parsed_nodes(nodes: &[NodeRecord], metas: &[ParsedTurnWireMeta]) -> Self {
        let mut frontier = Self::new(0);
        for (node, meta) in nodes.iter().zip(metas.iter()) {
            frontier.push_node_with_meta(Arc::new(node.clone()), meta.clone());
        }
        frontier
    }

    /// Returns all nodes currently tracked by the frontier (frozen compacted prefix + live tail).
    #[must_use]
    pub fn nodes(&self) -> &[Arc<NodeRecord>] {
        &self.nodes
    }

    /// Returns pre-parsed wire metadata parallel to [`Self::nodes`].
    #[must_use]
    pub(crate) fn metas(&self) -> &[ParsedTurnWireMeta] {
        &self.metas
    }

    /// Returns the running token total across all nodes currently in the frontier.
    #[must_use]
    pub const fn total_tokens(&self) -> u64 {
        self.total_tokens
    }

    /// Returns the inclusive index of the last frozen compacted tool node, if any.
    #[must_use]
    pub const fn compact_upto_idx(&self) -> Option<usize> {
        self.compact_upto_idx
    }

    /// Returns the ID of the latest branch head node appended to this frontier.
    #[must_use]
    pub fn branch_head_id(&self) -> Option<&str> {
        self.branch_head_id.as_deref()
    }

    /// Returns the policy hash this frontier was built with.
    #[must_use]
    pub const fn policy_hash(&self) -> u64 {
        self.policy_hash
    }

    /// Appends a single `Arc<NodeRecord>` into the live tail in O(1) amortized time.
    pub fn push_node(&mut self, node: Arc<NodeRecord>) {
        let meta = parse_turn_wire_meta_streaming(node.provider_meta_json.as_deref());
        self.push_node_with_meta(node, meta);
    }

    fn push_node_with_meta(&mut self, node: Arc<NodeRecord>, meta: ParsedTurnWireMeta) {
        let idx = self.nodes.len();
        let meta_tokens = replayed_meta_tokens_from_parsed(&meta);
        let tokens = count_node_tokens(&node, |_| meta_tokens);
        match node.role {
            NodeRole::Tool => self.tool_positions.push(idx),
            NodeRole::Assistant => self.last_assistant_idx = Some(idx),
            NodeRole::CompactionSummary => self.latest_summary_id = Some(node.id.clone()),
            _ => {}
        }
        self.branch_head_id = Some(node.id.clone());
        self.total_tokens = self.total_tokens.saturating_add(tokens);
        self.tail_content_chars = self.tail_content_chars.saturating_add(node.content.len());
        self.tail_meta_tokens = self.tail_meta_tokens.saturating_add(meta_tokens);
        self.nodes.push(node);
        self.metas.push(meta);
        self.node_tokens.push(tokens);
        self.node_meta_tokens.push(meta_tokens);
    }

    /// Appends `new_nodes` and advances tool-output compaction incrementally from
    /// `compact_upto_idx`, reusing existing `Arc<NodeRecord>` handles for all previously frozen
    /// prefix nodes without deep cloning or reparsing `ParsedHistory`.
    pub fn advance(
        &mut self,
        new_nodes: &[Arc<NodeRecord>],
        max_tool_chars: usize,
        cache_ratio_permille: u64,
        force_chunk: bool,
        history_open_available: bool,
    ) -> &[Arc<NodeRecord>] {
        for node in new_nodes {
            self.push_node(Arc::clone(node));
        }
        self.advance_compaction(
            max_tool_chars,
            cache_ratio_permille,
            force_chunk,
            history_open_available,
        );
        &self.nodes
    }

    /// Advances tool-output compaction incrementally from `compact_upto_idx` over the currently
    /// appended nodes. Frozen prefix nodes (`0..=prev_compact_upto_idx`) are never touched.
    pub(crate) fn advance_compaction(
        &mut self,
        max_tool_chars: usize,
        cache_ratio_permille: u64,
        force_chunk: bool,
        history_open_available: bool,
    ) {
        let quantum = if cache_ratio_permille <= 250 {
            TOOL_COMPACTION_STEP_QUANTUM
        } else {
            TOOL_COMPACTION_LOCAL_QUANTUM
        };
        let last_is_tool = self.nodes.last().is_some_and(|n| n.role == NodeRole::Tool);
        let unread_tail = trailing_unread_tool_count(
            self.nodes.len(),
            last_is_tool,
            self.last_assistant_idx,
            &self.tool_positions,
        );
        let target_count =
            (self.tool_positions.len().saturating_sub(unread_tail) / quantum) * quantum;
        let Some(&candidate_upto) = target_count
            .checked_sub(1)
            .and_then(|i| self.tool_positions.get(i))
        else {
            return;
        };
        if self
            .compact_upto_idx
            .is_some_and(|prev| candidate_upto <= prev)
        {
            return;
        }
        let prev_frozen_len = self.compact_upto_idx.map_or(0, |i| i.saturating_add(1));
        let cap = max_tool_chars.max(128);
        let final_upto = if force_chunk {
            candidate_upto
        } else {
            let prev_count = target_count.saturating_sub(quantum);
            let marginal_start = prev_count
                .checked_sub(1)
                .and_then(|i| self.tool_positions.get(i))
                .map_or(0, |&idx| idx.saturating_add(1))
                .max(prev_frozen_len);
            let Some(idx) = self.evaluate_marginal_break_even(
                (prev_frozen_len, marginal_start, candidate_upto),
                prev_count,
                cap,
                cache_ratio_permille,
            ) else {
                return;
            };
            idx
        };
        if self.compact_upto_idx.is_none_or(|prev| final_upto > prev) {
            self.freeze_range(prev_frozen_len, final_upto, cap, history_open_available);
        }
    }

    fn slice_tail_deltas(&self, start: usize, end_inclusive: usize) -> (usize, u64) {
        let mut chars = 0_usize;
        let mut meta_tok = 0_u64;
        for (n, &mt) in self
            .nodes
            .get(start..=end_inclusive)
            .unwrap_or_default()
            .iter()
            .zip(
                self.node_meta_tokens
                    .get(start..=end_inclusive)
                    .unwrap_or_default(),
            )
        {
            chars = chars.saturating_add(n.content.len());
            meta_tok = meta_tok.saturating_add(mt);
        }
        (chars, meta_tok)
    }

    fn evaluate_marginal_break_even(
        &self,
        bounds: (usize, usize, usize),
        prev_compact_count: usize,
        cap: usize,
        cache_ratio_permille: u64,
    ) -> Option<usize> {
        let (prev_frozen_len, marginal_start, candidate_upto) = bounds;
        let (newly_chars, newly_meta_tok) = self.slice_tail_deltas(prev_frozen_len, candidate_upto);
        let frozen_slice = self
            .nodes
            .get(prev_frozen_len..=candidate_upto)
            .unwrap_or_default();
        let frozen_metas = self
            .metas
            .get(prev_frozen_len..=candidate_upto)
            .unwrap_or_default();
        let overlay =
            ReadIndex::build_overlay(&self.reads, frozen_slice, frozen_metas, prev_frozen_len);
        let marg_nodes = self
            .nodes
            .get(marginal_start..=candidate_upto)
            .unwrap_or_default();
        let marg_metas = self
            .metas
            .get(marginal_start..=candidate_upto)
            .unwrap_or_default();
        if tool_compaction_breaks_even(
            marg_nodes,
            marg_metas,
            marginal_start,
            self.tail_content_chars.saturating_sub(newly_chars),
            self.tail_meta_tokens.saturating_sub(newly_meta_tok),
            cap,
            cache_ratio_permille,
            &self.reads,
            Some(&overlay),
        ) {
            return Some(candidate_upto);
        }
        prev_compact_count
            .checked_sub(1)
            .and_then(|i| self.tool_positions.get(i))
            .copied()
    }

    fn freeze_range(
        &mut self,
        prev_frozen_len: usize,
        final_upto_idx: usize,
        cap: usize,
        history_open_available: bool,
    ) {
        let (frozen_chars, frozen_meta_tok) =
            self.slice_tail_deltas(prev_frozen_len, final_upto_idx);
        self.tail_content_chars = self.tail_content_chars.saturating_sub(frozen_chars);
        self.tail_meta_tokens = self.tail_meta_tokens.saturating_sub(frozen_meta_tok);
        self.reads.extend_slice(
            None,
            self.nodes
                .get(prev_frozen_len..=final_upto_idx)
                .unwrap_or_default(),
            self.metas
                .get(prev_frozen_len..=final_upto_idx)
                .unwrap_or_default(),
            prev_frozen_len,
        );
        for idx in prev_frozen_len..=final_upto_idx {
            let Some(node) = self.nodes.get(idx).filter(|n| n.role == NodeRole::Tool) else {
                continue;
            };
            let Some(compacted) = compact_single_tool_node_arc(
                node,
                self.metas.get(idx),
                idx,
                cap,
                history_open_available,
                &self.reads,
            ) else {
                continue;
            };
            let meta_tok = self.node_meta_tokens.get(idx).copied().unwrap_or(0);
            let new_tok = count_node_tokens(&compacted, |_| meta_tok);
            if let Some(old_tok) = self.node_tokens.get_mut(idx) {
                self.total_tokens = self
                    .total_tokens
                    .saturating_sub(*old_tok)
                    .saturating_add(new_tok);
                *old_tok = new_tok;
            }
            if let Some(slot) = self.nodes.get_mut(idx) {
                *slot = compacted;
            }
        }
        self.compact_upto_idx = Some(final_upto_idx);
    }

    #[must_use]
    pub(crate) fn incremental_append_offset(
        &self,
        effective_nodes: &[NodeRecord],
        policy_hash: u64,
    ) -> Option<usize> {
        let len = self.nodes.len();
        if self.policy_hash != policy_hash || effective_nodes.len() < len {
            return None;
        }
        if len == 0 {
            return Some(0);
        }
        let prefix = effective_nodes.get(..len)?;
        let ends_ok = self.nodes.first().map(|n| n.id.as_str())
            == prefix.first().map(|n| n.id.as_str())
            && self.nodes.last().map(|n| n.id.as_str()) == prefix.last().map(|n| n.id.as_str());
        let summary_ok = self.latest_summary_id.as_deref().is_none_or(|sid| {
            prefix
                .iter()
                .rev()
                .find(|n| n.role == NodeRole::CompactionSummary)
                .is_some_and(|n| n.id == sid)
        });
        (ends_ok && summary_ok).then_some(len)
    }

    #[must_use]
    pub(crate) fn to_checkpoint(&self, thread_id: &str) -> Option<PersistedCompactionFrontier> {
        Some(PersistedCompactionFrontier {
            thread_id: thread_id.to_owned(),
            branch_head_id: self.branch_head_id.clone()?,
            policy_hash: self.policy_hash,
            compact_upto_idx: self.compact_upto_idx,
            compact_upto_node_id: self
                .compact_upto_idx
                .and_then(|i| self.nodes.get(i))
                .map(|n| n.id.clone()),
            latest_summary_id: self.latest_summary_id.clone(),
            total_tokens: self.total_tokens,
        })
    }

    pub(crate) fn save_checkpoint(
        &self,
        storage: &StorageHandle,
        thread_id: &str,
    ) -> BistreResult<()> {
        let Some(cp) = self.to_checkpoint(thread_id) else {
            return Ok(());
        };
        let encoded = serde_json::to_string(&cp)
            .map_err(|_| crate::tool_spill::err_internal("frontier_encode"))?;
        storage.set_kv_meta(
            format!("{COMPACTION_FRONTIER_KV_PREFIX}{thread_id}"),
            encoded,
        )
    }

    #[must_use]
    pub(crate) fn load_checkpoint(
        storage: &StorageHandle,
        thread_id: &str,
    ) -> Option<PersistedCompactionFrontier> {
        let key = format!("{COMPACTION_FRONTIER_KV_PREFIX}{thread_id}");
        let raw = crate::events::ok_or_warn(
            storage.get_kv_meta(&key),
            "compaction frontier checkpoint read failed",
        )??;
        match serde_json::from_str::<PersistedCompactionFrontier>(&raw) {
            Ok(cp) if cp.thread_id == thread_id => Some(cp),
            _ => None,
        }
    }

    pub(crate) fn invalidate_checkpoint(storage: &StorageHandle, thread_id: &str) {
        let key = format!("{COMPACTION_FRONTIER_KV_PREFIX}{thread_id}");
        if let Err(err) = storage.delete_kv_meta(key) {
            crate::events::warn_err(&err, "compaction frontier checkpoint invalidation failed");
        }
    }

    #[must_use]
    pub(crate) fn from_effective_nodes(
        effective_nodes: Vec<NodeRecord>,
        policy_hash: u64,
        max_tool_chars: usize,
        history_open_available: bool,
        checkpoint: Option<&PersistedCompactionFrontier>,
    ) -> Self {
        let mut frontier = Self::new(policy_hash);
        for node in effective_nodes {
            frontier.push_node(Arc::new(node));
        }
        if let Some(cp) = checkpoint
            && cp.policy_hash == policy_hash
            && cp.latest_summary_id == frontier.latest_summary_id
            && let (Some(upto_idx), Some(upto_id)) =
                (cp.compact_upto_idx, cp.compact_upto_node_id.as_deref())
            && frontier
                .nodes
                .get(upto_idx)
                .is_some_and(|n| n.id == upto_id)
        {
            frontier.freeze_range(0, upto_idx, max_tool_chars.max(128), history_open_available);
        }
        frontier
    }
}

#[cfg(test)]
#[path = "frontier_tests.rs"]
mod tests;
