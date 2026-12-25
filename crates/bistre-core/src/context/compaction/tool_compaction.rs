//! Threshold-gated tool-output compaction, structural superseded-read eviction, and
//! KV-cache break-even policy (`PM-P1-11`, `D4-2`, `D4-3`, `D4-4`).

use std::borrow::Borrow;
use std::collections::HashMap;

pub use bistre_protocol::compaction::{
    TOOL_COMPACTION_LOCAL_QUANTUM, TOOL_COMPACTION_STEP_QUANTUM, TOOL_COMPACTION_TRIGGER_PERCENT,
    TurnToolCompactionPolicy,
};
use bistre_protocol::compaction::{read_header_path, trailing_unread_tool_count};
use bistre_protocol::{NodeRecord, NodeRole};
use serde_json::Value;

use super::tool_break_even::{
    compact_single_tool_content, replayed_meta_tokens_from_parsed, tool_compaction_breaks_even,
};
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
    let quantum = if cache_ratio_permille <= 250 {
        TOOL_COMPACTION_STEP_QUANTUM
    } else {
        TOOL_COMPACTION_LOCAL_QUANTUM
    };
    let mut tool_positions = Vec::new();
    let mut last_assistant_idx = None;
    for (idx, node) in history.iter().enumerate() {
        match node.role {
            NodeRole::Tool => tool_positions.push(idx),
            NodeRole::Assistant => last_assistant_idx = Some(idx),
            _ => {}
        }
    }
    let last_is_tool = history.last().is_some_and(|n| n.role == NodeRole::Tool);
    let unread_tail = trailing_unread_tool_count(
        history.len(),
        last_is_tool,
        last_assistant_idx,
        &tool_positions,
    );
    let target_count = (tool_positions.len().saturating_sub(unread_tail) / quantum) * quantum;
    let Some(&candidate_upto) = target_count
        .checked_sub(1)
        .and_then(|i| tool_positions.get(i))
    else {
        return history.to_vec();
    };
    let cap = max_tool_chars.max(128);
    let reads = ReadIndex::build(
        history.get(..=candidate_upto).unwrap_or_default(),
        metas.get(..=candidate_upto).unwrap_or_default(),
    );
    let final_upto = if force_chunk {
        Some(candidate_upto)
    } else {
        select_break_even_upto(
            history,
            metas,
            &tool_positions,
            (target_count, quantum, candidate_upto),
            (cap, cache_ratio_permille),
            &reads,
        )
    };
    let Some(upto) = final_upto else {
        return history.to_vec();
    };
    let active_reads = if upto == candidate_upto {
        reads
    } else {
        ReadIndex::build(
            history.get(..=upto).unwrap_or_default(),
            metas.get(..=upto).unwrap_or_default(),
        )
    };
    let mut out = history.to_vec();
    for idx in 0..=upto {
        if let Some(node) = out.get_mut(idx)
            && node.role == NodeRole::Tool
            && let Some(new_content) = compact_single_tool_content(
                node,
                metas.get(idx),
                idx,
                cap,
                history_open_available,
                &active_reads,
            )
        {
            node.content = new_content;
        }
    }
    out
}

fn select_break_even_upto(
    history: &[NodeRecord],
    metas: &[ParsedTurnWireMeta],
    tool_positions: &[usize],
    bounds: (usize, usize, usize),
    policy: (usize, u64),
    reads: &ReadIndex,
) -> Option<usize> {
    let (target_count, quantum, candidate_upto) = bounds;
    let (cap, cache_ratio_permille) = policy;
    let prev_count = target_count.saturating_sub(quantum);
    let marginal_start = prev_count
        .checked_sub(1)
        .and_then(|i| tool_positions.get(i))
        .map_or(0, |&idx| idx.saturating_add(1));
    let tail_start = candidate_upto.saturating_add(1);
    let (suffix_chars, suffix_meta_tokens) = history
        .get(tail_start..)
        .unwrap_or_default()
        .iter()
        .zip(metas.get(tail_start..).unwrap_or_default())
        .fold((0_usize, 0_u64), |(chars, meta_tok), (n, meta)| {
            (
                chars.saturating_add(n.content.len()),
                meta_tok.saturating_add(replayed_meta_tokens_from_parsed(meta)),
            )
        });
    if tool_compaction_breaks_even(
        history
            .get(marginal_start..=candidate_upto)
            .unwrap_or_default(),
        metas
            .get(marginal_start..=candidate_upto)
            .unwrap_or_default(),
        marginal_start,
        suffix_chars,
        suffix_meta_tokens,
        cap,
        cache_ratio_permille,
        reads,
        None,
    ) {
        return Some(candidate_upto);
    }
    prev_count
        .checked_sub(1)
        .and_then(|i| tool_positions.get(i))
        .copied()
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

#[derive(Debug, Default)]
pub(super) struct ReadIndex {
    call_paths: HashMap<String, String>,
    latest: HashMap<String, (usize, String)>,
}

impl ReadIndex {
    pub(super) fn build<N: Borrow<NodeRecord>>(nodes: &[N], metas: &[ParsedTurnWireMeta]) -> Self {
        let mut idx = Self::default();
        idx.extend_slice(None, nodes, metas, 0);
        idx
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
