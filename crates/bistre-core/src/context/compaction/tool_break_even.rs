//! Marginal break-even accounting, unread-tail protection, and single-node tool compaction.

use std::borrow::Borrow;
use std::sync::Arc;

use bistre_protocol::compaction::cache_break_even_allows;
use bistre_protocol::{NodeRecord, NodeRole};
use serde_json::Value;

use super::tool_compaction::ReadIndex;
use crate::replay_policy::{ParsedTurnWireMeta, ReasoningBlock};
use crate::tokenizer::count_tokens;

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

pub(super) fn compact_single_tool_node_arc(
    node: &Arc<NodeRecord>,
    meta: Option<&ParsedTurnWireMeta>,
    idx: usize,
    cap: usize,
    history_open_available: bool,
    reads: &ReadIndex,
) -> Option<Arc<NodeRecord>> {
    let new_content = if let Some((path, newer_id)) = reads.superseded(None, node, meta, idx) {
        if history_open_available {
            format!(
                "[dedup: read `{path}` superseded by node {newer_id}; history_open(\"{}\") restores]",
                node.id
            )
        } else {
            format!("[dedup: read `{path}` superseded by node {newer_id}]")
        }
    } else if node.content.chars().count() > cap {
        crate::compaction_salience::compact_tool_salience_with_hint(
            &node.content,
            &node.id,
            cap,
            history_open_available,
        )
    } else {
        return None;
    };
    let mut updated = (**node).clone();
    updated.content = new_content;
    Some(Arc::new(updated))
}

/// Evaluates marginal KV-cache break-even by inspecting ONLY the marginal quantum slice
/// (`marginal_nodes`) and precomputed suffix totals (`suffix_chars`, `suffix_meta_tokens`),
/// avoiding any full-history scan or `ReadIndex` rebuild.
#[expect(
    clippy::too_many_arguments,
    reason = "Explicit marginal break-even parameters."
)]
pub(super) fn tool_compaction_breaks_even<N: Borrow<NodeRecord>>(
    marginal_nodes: &[N],
    marginal_metas: &[ParsedTurnWireMeta],
    marginal_start_idx: usize,
    suffix_chars: usize,
    suffix_meta_tokens: u64,
    cap: usize,
    cache_ratio_permille: u64,
    reads: &ReadIndex,
    overlay: Option<&ReadIndex>,
) -> bool {
    let mut removed_chars = 0_usize;
    for (offset, raw_node) in marginal_nodes.iter().enumerate() {
        let node = raw_node.borrow();
        if node.role != NodeRole::Tool {
            continue;
        }
        let idx = marginal_start_idx.saturating_add(offset);
        let meta = marginal_metas.get(offset);
        let is_superseded = match overlay {
            Some(ov) => ov.superseded(Some(reads), node, meta, idx).is_some(),
            None => reads.superseded(None, node, meta, idx).is_some(),
        };
        let keep = if is_superseded { 120 } else { cap };
        removed_chars = removed_chars.saturating_add(node.content.len().saturating_sub(keep));
    }
    let est_removed = u64::try_from(removed_chars / 4).unwrap_or(u64::MAX);
    let est_suffix = u64::try_from(suffix_chars / 4)
        .unwrap_or(u64::MAX)
        .saturating_add(suffix_meta_tokens);
    cache_break_even_allows(est_removed, est_suffix, 12, cache_ratio_permille)
}
