//! Marginal break-even accounting, unread-tail protection, and single-node tool compaction.

use std::collections::HashMap;

use bistre_protocol::{NodeRecord, NodeRole};
use serde_json::Value;

use super::tool_compaction::is_superseded_read;
use crate::replay_policy::ParsedTurnWireMeta;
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
    let count = count_tokens;
    let mut total = 0_u64;
    for call in &meta.tool_calls {
        total = total
            .saturating_add(count(&call.name))
            .saturating_add(count(&call.arguments_json))
            .saturating_add(8);
    }
    for block in &meta.reasoning_blocks {
        use crate::replay_policy::ReasoningBlock as B;
        let tokens = match block {
            B::OpenAiReasoning {
                summary,
                encrypted_content,
                ..
            } => count(&Value::Array(summary.clone()).to_string())
                .saturating_add(count(encrypted_content)),
            B::AnthropicThinking {
                thinking,
                signature,
            } => count(thinking).saturating_add(count(signature)),
            B::AnthropicRedactedThinking { data } => count(data),
            B::AnthropicCompaction { content } => count(content),
            B::GeminiThought { text, signature } => {
                count(text).saturating_add(signature.as_deref().map_or(0, count))
            }
            B::PlainReasoning { text } => count(text),
            B::GeminiTextSignature { signature } => count(signature),
            B::GeminiPictureSignatures { signatures } => signatures
                .iter()
                .fold(0, |sum: u64, s| sum.saturating_add(count(s))),
            B::OpenRouterDetails { details } => count(&Value::Array(details.clone()).to_string()),
        };
        total = total.saturating_add(tokens);
    }
    total
}

pub(super) fn unread_trailing_tool_count(
    history: &[NodeRecord],
    tool_positions: &[usize],
) -> usize {
    if tool_positions.is_empty() {
        return 0;
    }
    if let Some(last_asst_idx) = history
        .iter()
        .rposition(|node| node.role == NodeRole::Assistant)
    {
        tool_positions
            .iter()
            .rev()
            .take_while(|&&pos| pos > last_asst_idx)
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
    if let Some((path, newer_id)) = is_superseded_read(node, meta, idx, call_paths, latest_read_idx)
    {
        let mut cloned = node.clone();
        cloned.content = if history_open_available {
            format!(
                "[dedup: read `{path}` superseded by node {newer_id}; history_open(\"{}\") restores]",
                node.id
            )
        } else {
            format!("[dedup: read `{path}` superseded by node {newer_id}]")
        };
        return cloned;
    }
    if node.content.chars().count() > cap {
        let mut cloned = node.clone();
        cloned.content = crate::compaction_salience::compact_tool_salience_with_hint(
            &node.content,
            &node.id,
            cap,
            history_open_available,
        );
        return cloned;
    }
    node.clone()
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
    let mut removed_chars = 0_usize;
    let mut suffix_chars = 0_usize;
    let mut suffix_meta_tokens = 0_u64;
    for (idx, node) in history.iter().enumerate() {
        if idx >= marginal_start_idx && idx <= compact_upto_idx && node.role == NodeRole::Tool {
            let len = node.content.len();
            if is_superseded_read(node, metas.get(idx), idx, call_paths, latest_read_idx).is_some()
            {
                removed_chars = removed_chars.saturating_add(len.saturating_sub(120));
            } else if len > cap {
                removed_chars = removed_chars.saturating_add(len.saturating_sub(cap));
            }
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
