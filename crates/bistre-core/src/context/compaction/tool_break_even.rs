//! Marginal break-even accounting, unread-tail protection, and single-node tool compaction.

use std::collections::HashMap;

use bistre_protocol::{NodeRecord, NodeRole};
use serde_json::Value;

use super::tool_compaction::is_superseded_read;
use crate::replay_policy::{ParsedTurnWireMeta, ReasoningBlock};
use crate::tokenizer::count_tokens;

/// Closed-form prefix-cache break-even test (`arXiv:2611.22238`):
/// returns `true` only when `R * c * B > (1 - c) * S`, where `c = cache_ratio_permille / 1000`.
#[must_use]
pub(crate) fn cache_break_even_allows(
    removed_tokens: u64,
    suffix_tokens: u64,
    remaining_turns_est: u64,
    cache_ratio_permille: u64,
) -> bool {
    if removed_tokens == 0 {
        return false;
    }
    let c = cache_ratio_permille.min(1_000);
    let lhs = u128::from(remaining_turns_est)
        .saturating_mul(u128::from(c))
        .saturating_mul(u128::from(removed_tokens));
    let rhs = u128::from(1_000 - c).saturating_mul(u128::from(suffix_tokens));
    lhs > rhs
}

pub(super) fn replayed_meta_tokens_from_parsed(meta: &ParsedTurnWireMeta) -> u64 {
    let calls: u64 = meta.tool_calls.iter().fold(0, |acc, c| {
        acc.saturating_add(count_tokens(&c.name))
            .saturating_add(count_tokens(&c.arguments_json))
            .saturating_add(8)
    });
    meta.reasoning_blocks.iter().fold(calls, |acc, b| {
        let t = match b {
            ReasoningBlock::OpenAiReasoning {
                summary,
                encrypted_content,
                ..
            } => count_tokens(&Value::Array(summary.clone()).to_string())
                .saturating_add(count_tokens(encrypted_content)),
            ReasoningBlock::AnthropicThinking {
                thinking,
                signature,
            } => count_tokens(thinking).saturating_add(count_tokens(signature)),
            ReasoningBlock::AnthropicRedactedThinking { data } => count_tokens(data),
            ReasoningBlock::AnthropicCompaction { content } => count_tokens(content),
            ReasoningBlock::GeminiThought { text, signature } => {
                count_tokens(text).saturating_add(signature.as_deref().map_or(0, count_tokens))
            }
            ReasoningBlock::PlainReasoning { text } => count_tokens(text),
            ReasoningBlock::GeminiTextSignature { signature } => count_tokens(signature),
            ReasoningBlock::GeminiPictureSignatures { signatures } => signatures
                .iter()
                .fold(0, |s: u64, sig| s.saturating_add(count_tokens(sig))),
            ReasoningBlock::OpenRouterDetails { details } => {
                count_tokens(&Value::Array(details.clone()).to_string())
            }
        };
        acc.saturating_add(t)
    })
}

pub(super) fn unread_trailing_tool_count(
    history: &[NodeRecord],
    tool_positions: &[usize],
) -> usize {
    if tool_positions.is_empty() {
        return 0;
    }
    if let Some(last_asst) = history.iter().rposition(|n| n.role == NodeRole::Assistant) {
        tool_positions
            .iter()
            .rev()
            .take_while(|&&pos| pos > last_asst)
            .count()
    } else {
        usize::from(history.last().is_some_and(|n| n.role == NodeRole::Tool))
    }
}

#[expect(
    clippy::too_many_arguments,
    reason = "Applies read-dedup and salience truncation to a single compacted tool node."
)]
pub(super) fn compact_single_tool_node(
    node: &NodeRecord,
    meta: Option<&ParsedTurnWireMeta>,
    idx: usize,
    cap: usize,
    history_open_available: bool,
    call_paths: &HashMap<String, String>,
    latest_read_idx: &HashMap<String, (usize, String)>,
) -> NodeRecord {
    let mut cloned = node.clone();
    if let Some((path, newer_id)) = is_superseded_read(node, meta, idx, call_paths, latest_read_idx)
    {
        cloned.content = if history_open_available {
            format!(
                "[dedup: read `{path}` superseded by node {newer_id}; history_open(\"{}\") restores]",
                node.id
            )
        } else {
            format!("[dedup: read `{path}` superseded by node {newer_id}]")
        };
    } else if node.content.chars().count() > cap {
        cloned.content = crate::compaction_salience::compact_tool_salience_with_hint(
            &node.content,
            &node.id,
            cap,
            history_open_available,
        );
    }
    cloned
}

#[expect(
    clippy::too_many_arguments,
    reason = "Explicit pre-parsed metadata and read-position indices for marginal break-even estimation."
)]
pub(super) fn tool_compaction_breaks_even(
    history: &[NodeRecord],
    metas: &[ParsedTurnWireMeta],
    marginal_start_idx: usize,
    compact_upto_idx: usize,
    cap: usize,
    cache_ratio_permille: u64,
    call_paths: &HashMap<String, String>,
    latest_read_idx: &HashMap<String, (usize, String)>,
) -> bool {
    let (mut removed_chars, mut suffix_chars, mut suffix_meta_tokens) = (0_usize, 0_usize, 0_u64);
    for (idx, node) in history.iter().enumerate() {
        if idx >= marginal_start_idx && idx <= compact_upto_idx && node.role == NodeRole::Tool {
            let len = node.content.len();
            let keep = if is_superseded_read(node, metas.get(idx), idx, call_paths, latest_read_idx)
                .is_some()
            {
                120
            } else {
                cap
            };
            removed_chars = removed_chars.saturating_add(len.saturating_sub(keep));
        } else if idx > compact_upto_idx {
            suffix_chars = suffix_chars.saturating_add(node.content.len());
            if let Some(meta) = metas.get(idx) {
                suffix_meta_tokens =
                    suffix_meta_tokens.saturating_add(replayed_meta_tokens_from_parsed(meta));
            }
        }
    }
    let est_removed = u64::try_from(removed_chars / 4).unwrap_or(u64::MAX);
    let est_suffix = u64::try_from(suffix_chars / 4)
        .unwrap_or(u64::MAX)
        .saturating_add(suffix_meta_tokens);
    cache_break_even_allows(est_removed, est_suffix, 12, cache_ratio_permille)
}
