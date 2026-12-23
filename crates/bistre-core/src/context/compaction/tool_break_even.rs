//! Marginal break-even accounting, unread-tail protection, and single-node tool compaction.

use bistre_protocol::{NodeRecord, NodeRole};
use serde_json::Value;

use super::tool_compaction::ReadIndex;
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
    lhs > u128::from(1_000 - c).saturating_mul(u128::from(suffix_tokens))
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
            ReasoningBlock::GeminiThought { text, signature } => {
                count_tokens(text).saturating_add(signature.as_deref().map_or(0, count_tokens))
            }
            ReasoningBlock::AnthropicRedactedThinking { data: s }
            | ReasoningBlock::AnthropicCompaction { content: s }
            | ReasoningBlock::PlainReasoning { text: s }
            | ReasoningBlock::GeminiTextSignature { signature: s } => count_tokens(s),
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
    match history.iter().rposition(|n| n.role == NodeRole::Assistant) {
        Some(last_asst) => tool_positions
            .iter()
            .rev()
            .take_while(|&&p| p > last_asst)
            .count(),
        None => usize::from(history.last().is_some_and(|n| n.role == NodeRole::Tool)),
    }
}

pub(super) fn compact_single_tool_node(
    node: &NodeRecord,
    meta: Option<&ParsedTurnWireMeta>,
    idx: usize,
    cap: usize,
    history_open_available: bool,
    reads: &ReadIndex,
) -> NodeRecord {
    let mut cloned = node.clone();
    if let Some((path, newer_id)) = reads.superseded(node, meta, idx) {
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
    reason = "Explicit marginal break-even parameters."
)]
pub(super) fn tool_compaction_breaks_even(
    history: &[NodeRecord],
    metas: &[ParsedTurnWireMeta],
    marginal_start_idx: usize,
    compact_upto_idx: usize,
    cap: usize,
    cache_ratio_permille: u64,
    reads: &ReadIndex,
) -> bool {
    let (mut removed_chars, mut suffix_chars, mut suffix_meta_tokens) = (0_usize, 0_usize, 0_u64);
    for (idx, node) in history.iter().enumerate() {
        if idx >= marginal_start_idx && idx <= compact_upto_idx && node.role == NodeRole::Tool {
            let keep = reads
                .superseded(node, metas.get(idx), idx)
                .map_or(cap, |_| 120);
            removed_chars = removed_chars.saturating_add(node.content.len().saturating_sub(keep));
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
