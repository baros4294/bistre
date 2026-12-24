//! Threshold-gated tool-output compaction, structural superseded-read eviction, and
//! KV-cache break-even policy (`PM-P1-11`, `D4-2`, `D4-3`, `D4-4`).

use std::borrow::Borrow;
use std::collections::HashMap;

use bistre_protocol::compaction::read_header_path;
pub use bistre_protocol::compaction::{
    TOOL_COMPACTION_LOCAL_QUANTUM, TOOL_COMPACTION_STEP_QUANTUM, TOOL_COMPACTION_TRIGGER_PERCENT,
    TurnToolCompactionPolicy,
};
use bistre_protocol::{NodeRecord, NodeRole};
use serde_json::Value;

use super::frontier::CompactionFrontier;
use super::tool_break_even::replayed_meta_tokens_from_parsed;
use crate::context::parsed_history::ParsedHistory;
use crate::replay_policy::{ParsedTurnWireMeta, StoredToolCall, parse_turn_wire_meta};
use crate::tokenizer::count_node_tokens;

fn should_compact_for_turn(
    nodes: &[NodeRecord],
    metas: &[ParsedTurnWireMeta],
    policy: &TurnToolCompactionPolicy,
) -> bool {
    let Some(win) = policy
        .ctx_window
        .filter(|&w| w > 0 && !policy.is_continuing)
    else {
        return false;
    };
    let branch_tokens = nodes.iter().zip(metas).fold(0_u64, |sum, (node, meta)| {
        sum.saturating_add(count_node_tokens(node, |_| {
            replayed_meta_tokens_from_parsed(meta)
        }))
    });
    policy
        .base_tokens
        .saturating_add(branch_tokens)
        .saturating_mul(100)
        >= win.saturating_mul(TOOL_COMPACTION_TRIGGER_PERCENT)
}

/// Compacts tool outputs ONLY when `!is_continuing`, context fill reaches `>= 60%` of
/// `ctx_window`, and [`cache_break_even_allows`] holds (`force_chunk = false`).
#[must_use]
pub fn compact_tool_outputs_for_turn(
    history: &[NodeRecord],
    policy: &TurnToolCompactionPolicy,
) -> Vec<NodeRecord> {
    if policy.is_continuing || policy.ctx_window.is_none_or(|w| w == 0) {
        return history.to_vec();
    }
    compact_tool_outputs_for_turn_parsed(ParsedHistory::from_vec(history.to_vec()), policy)
        .into_parts()
        .0
}

/// [`compact_tool_outputs_for_turn`] over pre-parsed history without re-parsing metadata.
#[must_use]
pub(crate) fn compact_tool_outputs_for_turn_parsed(
    history: ParsedHistory<Vec<NodeRecord>>,
    policy: &TurnToolCompactionPolicy,
) -> ParsedHistory<Vec<NodeRecord>> {
    if !should_compact_for_turn(history.nodes(), history.metas(), policy) {
        return history;
    }
    let nodes = compact_tool_outputs_with_policy_with_metas(
        history.nodes(),
        history.metas(),
        policy.max_tool_chars,
        policy.cache_ratio_permille,
        false,
        policy.history_open_available,
    );
    ParsedHistory::from_parts(nodes, history.into_parts().1)
}

/// Compacts stale `NodeRole::Tool` outputs in discrete 16-step batches for unit tests.
#[cfg(test)]
pub(crate) fn compact_tool_outputs_quantized(
    history: &[NodeRecord],
    max_tool_chars: usize,
) -> Vec<NodeRecord> {
    compact_tool_outputs_with_policy(history, max_tool_chars, 100, true, false)
}

/// Tier-1 deterministic chunked deduplication + salience masking with explicit recall-hint gating.
pub fn compact_tool_outputs_with_policy(
    history: &[NodeRecord],
    max_tool_chars: usize,
    cache_ratio_permille: u64,
    force_chunk: bool,
    history_open_available: bool,
) -> Vec<NodeRecord> {
    let parsed = ParsedHistory::from_slice(history);
    compact_tool_outputs_with_policy_with_metas(
        parsed.nodes(),
        parsed.metas(),
        max_tool_chars,
        cache_ratio_permille,
        force_chunk,
        history_open_available,
    )
}

pub(crate) fn compact_tool_outputs_with_policy_with_metas(
    history: &[NodeRecord],
    metas: &[ParsedTurnWireMeta],
    max_tool_chars: usize,
    cache_ratio_permille: u64,
    force_chunk: bool,
    history_open_available: bool,
) -> Vec<NodeRecord> {
    let mut frontier = CompactionFrontier::from_parsed_nodes(history, metas);
    frontier.advance_compaction(
        max_tool_chars,
        cache_ratio_permille,
        force_chunk,
        history_open_available,
    );
    frontier.nodes().iter().map(|n| (**n).clone()).collect()
}

fn extract_read_call_path(call: &StoredToolCall) -> Option<String> {
    if call.name != "read" {
        return None;
    }
    let Ok(args) = serde_json::from_str::<Value>(&call.arguments_json) else {
        return None;
    };
    let path = args.get("path").and_then(Value::as_str).map(str::trim)?;
    (!path.is_empty() && !path.starts_with("blob:")).then(|| path.to_owned())
}

#[cfg(test)]
std::thread_local! {
    static READ_INDEX_FULL_BUILD_CALLS: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
}

#[cfg(test)]
pub(crate) fn reset_read_index_full_build_count() {
    READ_INDEX_FULL_BUILD_CALLS.with(|c| c.set(0));
}

#[cfg(test)]
pub(crate) fn read_index_full_build_count() -> usize {
    READ_INDEX_FULL_BUILD_CALLS.with(std::cell::Cell::get)
}

#[derive(Debug, Default)]
pub(super) struct ReadIndex {
    call_paths: HashMap<String, String>,
    latest: HashMap<String, (usize, String)>,
}

impl ReadIndex {
    pub(super) fn build<N: Borrow<NodeRecord>>(nodes: &[N], metas: &[ParsedTurnWireMeta]) -> Self {
        #[cfg(test)]
        READ_INDEX_FULL_BUILD_CALLS.with(|c| c.set(c.get().saturating_add(1)));
        let mut idx = Self::default();
        idx.extend_slice(None, nodes, metas, 0);
        idx
    }

    pub(super) fn build_overlay<N: Borrow<NodeRecord>>(
        base: &Self,
        nodes: &[N],
        metas: &[ParsedTurnWireMeta],
        start_idx: usize,
    ) -> Self {
        let mut overlay = Self::default();
        overlay.extend_slice(Some(base), nodes, metas, start_idx);
        overlay
    }

    pub(super) fn extend_slice<N: Borrow<NodeRecord>>(
        &mut self,
        base: Option<&Self>,
        nodes: &[N],
        metas: &[ParsedTurnWireMeta],
        start_idx: usize,
    ) {
        for (raw_node, meta) in nodes.iter().zip(metas) {
            if raw_node.borrow().role == NodeRole::Assistant {
                for call in &meta.tool_calls {
                    if let Some(path) = extract_read_call_path(call) {
                        self.call_paths.insert(call.call_id.clone(), path);
                    }
                }
            }
        }
        for (offset, (raw_node, meta)) in nodes.iter().zip(metas).enumerate() {
            let node = raw_node.borrow();
            if node.role == NodeRole::Tool
                && let Some(path) = tool_node_read_path(
                    node,
                    Some(meta),
                    &self.call_paths,
                    base.map(|b| &b.call_paths),
                )
            {
                self.latest
                    .insert(path.to_owned(), (start_idx + offset, node.id.clone()));
            }
        }
    }

    pub(super) fn superseded<'a>(
        &'a self,
        base: Option<&'a Self>,
        node: &'a NodeRecord,
        meta: Option<&ParsedTurnWireMeta>,
        idx: usize,
    ) -> Option<(&'a str, &'a str)> {
        let path = tool_node_read_path(node, meta, &self.call_paths, base.map(|b| &b.call_paths))?;
        if let Some((key, (latest_idx, latest_id))) = self.latest.get_key_value(path)
            && *latest_idx > idx
        {
            return Some((key.as_str(), latest_id.as_str()));
        }
        let (key, (latest_idx, latest_id)) = base?.latest.get_key_value(path)?;
        (*latest_idx > idx).then_some((key.as_str(), latest_id.as_str()))
    }
}

fn tool_node_read_path<'a>(
    node: &'a NodeRecord,
    meta: Option<&ParsedTurnWireMeta>,
    call_paths: &'a HashMap<String, String>,
    fallback_paths: Option<&'a HashMap<String, String>>,
) -> Option<&'a str> {
    if let Some(p) = read_header_path(&node.content) {
        return Some(p);
    }
    let cid = &meta?.tool_result.as_ref()?.call_id;
    call_paths
        .get(cid)
        .or_else(|| fallback_paths.and_then(|fb| fb.get(cid)))
        .map(String::as_str)
}

/// Structurally evicts earlier `NodeRole::Tool` reads of the same `file_path` before summarizing
/// a compacted span (`D4-3`) so stale file snapshots never crowd out the latest read.
pub(crate) fn evict_superseded_reads_for_summary<'a>(
    nodes: &[&'a NodeRecord],
) -> Vec<&'a NodeRecord> {
    let metas: Vec<ParsedTurnWireMeta> = nodes
        .iter()
        .map(|node| parse_turn_wire_meta(node.provider_meta_json.as_deref()))
        .collect();
    let reads = ReadIndex::build(nodes, &metas);
    nodes
        .iter()
        .zip(&metas)
        .enumerate()
        .filter_map(|(idx, (&node, meta))| {
            let superseded = node.role == NodeRole::Tool
                && reads.superseded(None, node, Some(meta), idx).is_some();
            (!superseded).then_some(node)
        })
        .collect()
}
