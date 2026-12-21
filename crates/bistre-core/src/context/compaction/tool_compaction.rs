//! Threshold-gated tool-output compaction, structural superseded-read eviction, and
//! KV-cache break-even policy (`PM-P1-11`, `D4-2`, `D4-3`, `D4-4`).

use std::borrow::Borrow;
use std::collections::HashMap;

use bistre_protocol::{NodeRecord, NodeRole};
use serde_json::Value;

use crate::context::parsed_history::ParsedHistory;
use crate::replay_policy::{ParsedTurnWireMeta, StoredToolCall, parse_turn_wire_meta};
use crate::tokenizer::{count_node_tokens, count_tokens};

/// Batch size for quantized tool-output compaction on low-cache-price cloud APIs (`c <= 0.25`).
pub(crate) const TOOL_COMPACTION_STEP_QUANTUM: usize = 16;
/// Faster batch quantum for uncached / local endpoints (`c > 0.25`) where prefix rewrites are cheap.
pub(crate) const TOOL_COMPACTION_LOCAL_QUANTUM: usize = 8;
/// Context fill percentage below which tool outputs remain completely verbatim (`PM-P1-11`).
pub(crate) const TOOL_COMPACTION_TRIGGER_PERCENT: u64 = 60;

/// Gate parameters for threshold-controlled turn-level tool-output compaction (`PM-P1-11`, `D4-2`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct TurnToolCompactionPolicy {
    pub max_tool_chars: usize,
    pub ctx_window: Option<u64>,
    pub base_tokens: u64,
    pub cache_ratio_permille: u64,
    pub is_continuing: bool,
    pub history_open_available: bool,
}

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
    let parsed = ParsedHistory::from_vec(history.to_vec());
    compact_tool_outputs_for_turn_parsed(parsed, policy)
        .into_parts()
        .0
}

/// [`compact_tool_outputs_for_turn`] over pre-parsed history without re-parsing metadata.
/// Compaction only rewrites `NodeRecord.content`, so the parallel `metas` remain valid.
#[must_use]
pub(crate) fn compact_tool_outputs_for_turn_parsed(
    history: ParsedHistory<Vec<NodeRecord>>,
    policy: &TurnToolCompactionPolicy,
) -> ParsedHistory<Vec<NodeRecord>> {
    if !should_compact_for_turn(history.nodes(), history.metas(), policy) {
        return history;
    }
    let compacted_nodes = compact_tool_outputs_with_policy_with_metas(
        history.nodes(),
        history.metas(),
        policy.max_tool_chars,
        policy.cache_ratio_permille,
        false,
        policy.history_open_available,
    );
    let (_, metas) = history.into_parts();
    ParsedHistory::from_parts(compacted_nodes, metas)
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
    let tool_positions: Vec<usize> = history
        .iter()
        .enumerate()
        .filter_map(|(idx, node)| (node.role == NodeRole::Tool).then_some(idx))
        .collect();
    let compact_count = (tool_positions.len() / quantum) * quantum;
    let Some(&compact_upto_idx) = compact_count
        .checked_sub(1)
        .and_then(|i| tool_positions.get(i))
    else {
        return history.to_vec();
    };
    let cap = max_tool_chars.max(128);
    // Scan ONLY the already-frozen quantum prefix so live-tail reads never mutate cached prefix nodes.
    let prefix = history.get(..=compact_upto_idx).unwrap_or(history);
    let prefix_metas = metas.get(..=compact_upto_idx).unwrap_or(metas);
    let call_paths = collect_read_call_paths(prefix, prefix_metas);
    let latest_read_idx = collect_latest_read_positions(prefix, prefix_metas, &call_paths);

    if !force_chunk
        && !tool_compaction_breaks_even(
            history,
            prefix_metas,
            compact_upto_idx,
            cap,
            cache_ratio_permille,
            &call_paths,
            &latest_read_idx,
        )
    {
        return history.to_vec();
    }

    history
        .iter()
        .enumerate()
        .map(|(idx, node)| {
            if idx <= compact_upto_idx && node.role == NodeRole::Tool {
                if let Some((path, newer_id)) = is_superseded_read(
                    node,
                    prefix_metas.get(idx),
                    idx,
                    &call_paths,
                    &latest_read_idx,
                ) {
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
            }
            node.clone()
        })
        .collect()
}

#[expect(
    clippy::too_many_arguments,
    reason = "Explicit pre-parsed prefix metadata and read-position indices for break-even estimation."
)]
fn tool_compaction_breaks_even(
    history: &[NodeRecord],
    prefix_metas: &[ParsedTurnWireMeta],
    compact_upto_idx: usize,
    cap: usize,
    cache_ratio_permille: u64,
    call_paths: &HashMap<String, String>,
    latest_read_idx: &HashMap<String, (usize, String)>,
) -> bool {
    let mut removed_chars = 0_usize;
    let mut suffix_chars = 0_usize;
    for (idx, node) in history.iter().enumerate() {
        if idx <= compact_upto_idx && node.role == NodeRole::Tool {
            let len = node.content.len();
            if is_superseded_read(
                node,
                prefix_metas.get(idx),
                idx,
                call_paths,
                latest_read_idx,
            )
            .is_some()
            {
                removed_chars = removed_chars.saturating_add(len.saturating_sub(120));
            } else if len > cap {
                removed_chars = removed_chars.saturating_add(len.saturating_sub(cap));
            }
        } else if idx > compact_upto_idx {
            suffix_chars = suffix_chars.saturating_add(node.content.len());
        }
    }
    let est_removed = u64::try_from(removed_chars / 4).unwrap_or(u64::MAX);
    let est_suffix = u64::try_from(suffix_chars / 4).unwrap_or(u64::MAX);
    cache_break_even_allows(est_removed, est_suffix, 12, cache_ratio_permille)
}

pub(super) fn read_header_path(content: &str) -> Option<&str> {
    let first = content.lines().next()?.strip_prefix("# ")?;
    let path = first.split(" (lines ").next()?.trim();
    (!path.is_empty() && !path.starts_with("blob:")).then_some(path)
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

fn collect_read_call_paths<N: Borrow<NodeRecord>>(
    nodes: &[N],
    metas: &[ParsedTurnWireMeta],
) -> HashMap<String, String> {
    let mut by_call_id = HashMap::new();
    for (node, meta) in nodes.iter().zip(metas) {
        if node.borrow().role != NodeRole::Assistant {
            continue;
        }
        for call in &meta.tool_calls {
            if let Some(path) = extract_read_call_path(call) {
                by_call_id.insert(call.call_id.clone(), path);
            }
        }
    }
    by_call_id
}

fn tool_node_read_path<'a>(
    node: &'a NodeRecord,
    meta: Option<&ParsedTurnWireMeta>,
    call_paths: &'a HashMap<String, String>,
) -> Option<&'a str> {
    if let Some(p) = read_header_path(&node.content) {
        return Some(p);
    }
    let res = meta?.tool_result.as_ref()?;
    call_paths.get(&res.call_id).map(String::as_str)
}

fn collect_latest_read_positions<N: Borrow<NodeRecord>>(
    history: &[N],
    metas: &[ParsedTurnWireMeta],
    call_paths: &HashMap<String, String>,
) -> HashMap<String, (usize, String)> {
    let mut latest = HashMap::new();
    for (idx, (raw_node, meta)) in history.iter().zip(metas).enumerate() {
        let node = raw_node.borrow();
        if node.role == NodeRole::Tool
            && let Some(path) = tool_node_read_path(node, Some(meta), call_paths)
        {
            latest.insert(path.to_owned(), (idx, node.id.clone()));
        }
    }
    latest
}

fn is_superseded_read<'a>(
    node: &'a NodeRecord,
    meta: Option<&ParsedTurnWireMeta>,
    idx: usize,
    call_paths: &'a HashMap<String, String>,
    latest: &'a HashMap<String, (usize, String)>,
) -> Option<(&'a str, &'a str)> {
    let path = tool_node_read_path(node, meta, call_paths)?;
    let (key, (latest_idx, latest_id)) = latest.get_key_value(path)?;
    (*latest_idx > idx).then_some((key.as_str(), latest_id.as_str()))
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
    let call_paths = collect_read_call_paths(nodes, &metas);
    let latest_by_path = collect_latest_read_positions(nodes, &metas, &call_paths);
    nodes
        .iter()
        .zip(&metas)
        .enumerate()
        .filter_map(|(idx, (&node, meta))| {
            let superseded = node.role == NodeRole::Tool
                && is_superseded_read(node, Some(meta), idx, &call_paths, &latest_by_path)
                    .is_some();
            (!superseded).then_some(node)
        })
        .collect()
}

pub(super) fn extract_provenance_refs(nodes: &[&NodeRecord]) -> (Vec<String>, Vec<String>) {
    let mut files = Vec::new();
    let mut blobs = Vec::new();
    for node in nodes {
        if node.role == NodeRole::Tool {
            if let Some(path) = read_header_path(&node.content)
                && !files.iter().any(|f| f == path)
                && files.len() < 32
            {
                files.push(path.to_owned());
            }
            for token in node
                .content
                .split(|c: char| c.is_whitespace() || matches!(c, '"' | '\'' | ')' | ']'))
            {
                if let Some(blob) = token.strip_prefix("blob:")
                    && !blob.is_empty()
                    && !blobs.iter().any(|b| b == blob)
                    && blobs.len() < 16
                {
                    blobs.push(blob.to_owned());
                }
            }
        }
        let meta = parse_turn_wire_meta(node.provider_meta_json.as_deref());
        for call in meta.tool_calls {
            if let Ok(args) = serde_json::from_str::<Value>(&call.arguments_json)
                && let Some(path) = args.get("path").and_then(Value::as_str).map(str::trim)
                && !path.is_empty()
                && !path.starts_with("blob:")
                && !files.iter().any(|f| f == path)
                && files.len() < 32
            {
                files.push(path.to_owned());
            }
        }
    }
    (files, blobs)
}

pub(super) fn append_provenance_footer(
    mut body: String,
    count: usize,
    span: (&str, &str),
    touched_files: &[String],
    blob_refs: &[String],
    include_recall_hint: bool,
) -> String {
    if body.contains("[provenance:") {
        return body;
    }
    let mut parts = vec![format!("covered={count} msgs ({}..{})", span.0, span.1)];
    if !touched_files.is_empty() {
        parts.push(format!("files={}", touched_files.join(", ")));
    }
    if !blob_refs.is_empty() {
        parts.push(format!("blobs={}", blob_refs.join(", ")));
    }
    if include_recall_hint {
        parts.push("recall via history_search/history_open".to_owned());
    }
    body.push_str("\n\n[provenance: ");
    body.push_str(&parts.join(" | "));
    body.push(']');
    body
}
