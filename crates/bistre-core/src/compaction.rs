//! Reversible branch-safe context compaction, Fixed Context Start Pin, and prompt-cache prefix guard.
//!
//! Invariants:
//! - Original DAG nodes are NEVER deleted or overwritten.
//! - Compaction inserts a readable `NodeRole::CompactionSummary` node carrying `first_kept_node_id`
//!   and `compacted_count` in `provider_meta_json`.
//! - Undoing compaction deletes ONLY the `CompactionSummary` marker node, instantly restoring 100%
//!   of prior verbatim history.
//! - Stale tool outputs compact in 16-step batches so prompt-cache prefixes remain stable between
//!   compaction boundaries, and cross-provider reasoning handoffs preserve up to 8,000 chars.

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, NodeRecord, NodeRole};
use bistre_storage::StorageHandle;
use serde_json::{Value, json};

/// Exact offline BPE token count (`o200k_base` default) for compaction and prompt budgets.
pub(crate) fn estimate_tokens_for_text(text: &str) -> u64 {
    crate::tokenizer::count_tokens(text)
}

/// Exact offline BPE token count (`o200k_base` universal tokenizer).
pub(crate) fn estimate_tokens_for_model(text: &str, _model_id: Option<&str>) -> u64 {
    crate::tokenizer::count_tokens(text)
}

/// Counts total context tokens across system prompt and active branch history using the
/// universal embedded BPE tokenizer.
pub(crate) fn estimate_branch_tokens_for_model(
    system_prompt: &str,
    history: &[NodeRecord],
    _model_id: Option<&str>,
) -> u64 {
    let mut total = crate::tokenizer::count_tokens(system_prompt);
    for node in history {
        total = total.saturating_add(crate::tokenizer::count_tokens(&node.content));
        total = total.saturating_add(replayed_meta_tokens(node));
        total = total.saturating_add(6); // role/frame overhead
    }
    total
}

/// What replay sends besides the text: tool calls (name + arguments), a tool result's
/// output, and reasoning blocks (their text, or their opaque payload, which the provider counts
/// too). Over-counting an opaque payload only makes compaction start a little early.
fn replayed_meta_tokens(node: &NodeRecord) -> u64 {
    let meta = crate::replay_policy::parse_turn_wire_meta(node.provider_meta_json.as_deref());
    let count = crate::tokenizer::count_tokens;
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

/// The lowest and highest fill (percent of the context window) the user may pick for auto
/// compaction; the highest still leaves room for the reply.
pub(crate) const AUTO_COMPACT_MIN_PERCENT: u8 = 50;
pub(crate) const AUTO_COMPACT_MAX_PERCENT: u8 = 95;

/// The share of the context window kept free when a run shortens the chat once a request
/// would fill `at_percent` of it (Settings), clamped to the allowed range.
pub(crate) const fn auto_compact_reserve_percent(at_percent: u8) -> u8 {
    let at = if at_percent < AUTO_COMPACT_MIN_PERCENT {
        AUTO_COMPACT_MIN_PERCENT
    } else if at_percent > AUTO_COMPACT_MAX_PERCENT {
        AUTO_COMPACT_MAX_PERCENT
    } else {
        at_percent
    };
    100 - at
}

/// Returns `true` when estimated tokens cross the configurable compaction reserve threshold
/// (e.g., `reserve_percent = 20` triggers compaction once 80% of `context_window_tokens` is full).
pub(crate) fn should_auto_compact(
    estimated_tokens: u64,
    context_window_tokens: u64,
    reserve_percent: u8,
) -> bool {
    if context_window_tokens == 0 {
        return false;
    }
    let clamped_reserve = if reserve_percent > 50 {
        50
    } else {
        reserve_percent
    };
    let active_limit = context_window_tokens.saturating_mul(100 - u64::from(clamped_reserve)) / 100;
    estimated_tokens >= active_limit
}

/// Projects raw branch ancestry into the effective prompt window, honoring:
/// 1. Any user-pinned **Fixed Context Start** node (`pinned_start_node_id`), AND
/// 2. The latest active `NodeRole::CompactionSummary` node (sending `[CompactionSummary]` + kept suffix).
pub(crate) fn project_effective_history(
    branch: &[NodeRecord],
    pinned_start_node_id: Option<&str>,
) -> Vec<NodeRecord> {
    let start_slice = from_pin(branch, pinned_start_node_id);
    let Some((summary_pos, kept_pos)) = latest_summary_split(start_slice) else {
        return start_slice.to_vec();
    };
    let mut effective = vec![start_slice[summary_pos].clone()];
    effective.extend(
        start_slice[kept_pos..]
            .iter()
            .filter(|n| n.role != NodeRole::CompactionSummary)
            .cloned(),
    );
    effective
}

/// The messages the latest summary stands in for: on the branch from the context-start pin,
/// every message before the summary's first kept one. Their full text stays saved; the prompt
/// carries only the summary. Empty when nothing is condensed.
pub(crate) fn condensed_messages(
    branch: &[NodeRecord],
    pinned_start_node_id: Option<&str>,
) -> Vec<NodeRecord> {
    let start_slice = from_pin(branch, pinned_start_node_id);
    let Some((_, kept_pos)) = latest_summary_split(start_slice) else {
        return Vec::new();
    };
    start_slice[..kept_pos]
        .iter()
        .filter(|n| n.role != NodeRole::CompactionSummary)
        .cloned()
        .collect()
}

/// Whether a summary leads the history about to be sent. Role alternation may have merged it
/// with the next user message, so its `compaction` mark counts as well as its role.
pub(crate) fn history_opens_with_summary(history: &[NodeRecord]) -> bool {
    history.first().is_some_and(|n| {
        n.role == NodeRole::CompactionSummary
            || n.provider_meta_json
                .as_deref()
                .and_then(|m| serde_json::from_str::<Value>(m).ok())
                .is_some_and(|v| v.get("compaction") == Some(&Value::Bool(true)))
    })
}

fn from_pin<'a>(branch: &'a [NodeRecord], pinned_start_node_id: Option<&str>) -> &'a [NodeRecord] {
    pinned_start_node_id
        .and_then(|pin| branch.iter().position(|n| n.id == pin))
        .map_or(branch, |pos| &branch[pos..])
}

/// The latest summary's position and where the messages it keeps begin: its
/// `first_kept_node_id`, or the node right after the summary when that id is not on the branch.
fn latest_summary_split(nodes: &[NodeRecord]) -> Option<(usize, usize)> {
    let summary_pos = nodes
        .iter()
        .rposition(|n| n.role == NodeRole::CompactionSummary)?;
    let kept_pos = nodes[summary_pos]
        .provider_meta_json
        .as_deref()
        .and_then(|s| serde_json::from_str::<Value>(s).ok())
        .and_then(|v| {
            v.get("first_kept_node_id")
                .and_then(Value::as_str)
                .map(str::to_owned)
        })
        .and_then(|kept_id| nodes.iter().position(|n| n.id == kept_id))
        .unwrap_or(summary_pos + 1);
    Some((summary_pos, kept_pos))
}

/// Replay role used for alternation checks (`CompactionSummary` is replayed as a user turn).
const fn replay_role(role: NodeRole) -> Option<bool> {
    match role {
        NodeRole::User | NodeRole::CompactionSummary => Some(true),
        NodeRole::Assistant => Some(false),
        NodeRole::System | NodeRole::Tool => None,
    }
}

/// Batch size for quantized tool-output compaction on low-cache-price cloud APIs (`c <= 0.25`).
pub(crate) const TOOL_COMPACTION_STEP_QUANTUM: usize = 16;
/// Faster batch quantum for uncached / local endpoints (`c > 0.25`) where prefix rewrites are cheap.
pub(crate) const TOOL_COMPACTION_LOCAL_QUANTUM: usize = 8;
/// Default token budget retained verbatim at the tail during compaction (`OpenCode` V2 / LCM).
pub(crate) const DEFAULT_KEEP_RECENT_TOKENS: u64 = 15_000;

/// Character budget for cross-provider reasoning handoff (head + tail, never opaque signatures).
pub(crate) const MAX_CROSS_PROVIDER_REASONING_CHARS: usize = 8_000;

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
    let c = if cache_ratio_permille > 1_000 {
        1_000
    } else {
        cache_ratio_permille
    };
    let lhs = u128::from(remaining_turns_est)
        .saturating_mul(u128::from(c))
        .saturating_mul(u128::from(removed_tokens));
    let rhs = u128::from(1_000 - c).saturating_mul(u128::from(suffix_tokens));
    lhs > rhs
}

/// Compacts stale `NodeRole::Tool` outputs in discrete 16-step batches (head + tail + dedup)
/// so the shared prompt-cache prefix stays byte-identical across 15 consecutive tool turns.
pub(crate) fn compact_tool_outputs_quantized(
    history: &[NodeRecord],
    max_tool_chars: usize,
) -> Vec<NodeRecord> {
    compact_tool_outputs_cache_aware(history, max_tool_chars, 100, true)
}

/// Tier-1 deterministic chunked deduplication + head/tail observation masking.
/// Uses `K = 16` for discounted cloud caches (`c <= 0.25`) and `K = 8` for uncached/local
/// endpoints (`c > 0.25`), and verifies [`cache_break_even_allows`] unless `force_chunk` is set.
pub(crate) fn compact_tool_outputs_cache_aware(
    history: &[NodeRecord],
    max_tool_chars: usize,
    cache_ratio_permille: u64,
    force_chunk: bool,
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
    let compact_batches = tool_positions.len() / quantum;
    let compact_count = compact_batches * quantum;
    if compact_count == 0 {
        return history.to_vec();
    }
    let compact_upto_idx = tool_positions[compact_count - 1];
    let cap = max_tool_chars.max(128);
    let latest_read_idx = collect_latest_read_positions(history);

    if !force_chunk {
        let mut removed_chars = 0_usize;
        let mut suffix_chars = 0_usize;
        for (idx, node) in history.iter().enumerate() {
            if idx <= compact_upto_idx && node.role == NodeRole::Tool {
                let len = node.content.len();
                if is_superseded_read(node, idx, &latest_read_idx).is_some() {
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
        if !cache_break_even_allows(est_removed, est_suffix, 12, cache_ratio_permille) {
            return history.to_vec();
        }
    }

    history
        .iter()
        .enumerate()
        .map(|(idx, node)| {
            if idx <= compact_upto_idx && node.role == NodeRole::Tool {
                if let Some((path, newer_id)) = is_superseded_read(node, idx, &latest_read_idx) {
                    let mut cloned = node.clone();
                    cloned.content = format!(
                        "[dedup: read `{path}` superseded by node {newer_id}; history_open(\"{}\") restores]",
                        node.id
                    );
                    return cloned;
                }
                let char_len = node.content.chars().count();
                if char_len > cap {
                    let mut cloned = node.clone();
                    let half = cap / 2;
                    let head: String = node.content.chars().take(half).collect();
                    let tail: String = node
                        .content
                        .chars()
                        .skip(char_len.saturating_sub(half))
                        .collect();
                    cloned.content = format!(
                        "{head}\n[tool output compacted ({char_len} chars original; history_open(\"{}\") restores)]\n{tail}",
                        node.id
                    );
                    return cloned;
                }
            }
            node.clone()
        })
        .collect()
}

fn read_header_path(content: &str) -> Option<&str> {
    let first = content.lines().next()?.strip_prefix("# ")?;
    let path = first.split(" (lines ").next()?.trim();
    (!path.is_empty() && !path.starts_with("blob:")).then_some(path)
}

fn collect_latest_read_positions(
    history: &[NodeRecord],
) -> std::collections::HashMap<String, (usize, String)> {
    let mut latest = std::collections::HashMap::new();
    for (idx, node) in history.iter().enumerate() {
        if node.role == NodeRole::Tool
            && let Some(path) = read_header_path(&node.content)
        {
            latest.insert(path.to_owned(), (idx, node.id.clone()));
        }
    }
    latest
}

fn is_superseded_read<'a>(
    node: &NodeRecord,
    idx: usize,
    latest: &'a std::collections::HashMap<String, (usize, String)>,
) -> Option<(&'a str, &'a str)> {
    let path = read_header_path(&node.content)?;
    let (key, (latest_idx, latest_id)) = latest.get_key_value(path)?;
    (*latest_idx > idx).then_some((key.as_str(), latest_id.as_str()))
}

/// Formats reasoning text for replay when switching providers or wire dialects: preserves up to
/// [`MAX_CROSS_PROVIDER_REASONING_CHARS`] (head + tail) and never forwards opaque signatures.
#[must_use]
pub(crate) fn format_cross_provider_reasoning_handoff(reasoning: &str) -> String {
    let trimmed = reasoning.trim();
    let char_count = trimmed.chars().count();
    if char_count <= MAX_CROSS_PROVIDER_REASONING_CHARS {
        return trimmed.to_owned();
    }
    let half = MAX_CROSS_PROVIDER_REASONING_CHARS / 2;
    let head: String = trimmed.chars().take(half).collect();
    let tail: String = trimmed.chars().skip(char_count - half).collect();
    format!(
        "{head}\n[... {} chars omitted ...]\n{tail}",
        char_count - (half * 2)
    )
}

/// Merges `attachments` arrays inside `provider_meta_json` when two consecutive user-side turns
/// are coalesced, so deleting an assistant reply or compacting never silently drops attachments.
fn merge_node_attachments(prev: &mut NodeRecord, next: &NodeRecord) {
    let next_atts = crate::attachments::parse_node_attachments(next.provider_meta_json.as_deref());
    if next_atts.is_empty() {
        return;
    }
    let mut prev_meta = prev
        .provider_meta_json
        .as_deref()
        .and_then(|raw| serde_json::from_str::<Value>(raw).ok())
        .unwrap_or_else(|| json!({}));
    let mut combined =
        crate::attachments::parse_node_attachments(prev.provider_meta_json.as_deref());
    combined.extend(next_atts);
    if let Some(obj) = prev_meta.as_object_mut() {
        obj.insert("attachments".to_owned(), json!(combined));
        prev.provider_meta_json = Some(prev_meta.to_string());
    }
}

/// Post-compaction role-alternation validator: merges consecutive same-side turns (including
/// `CompactionSummary` + `User`, preserving all attachments!) and removes trailing assistant turns
/// so providers never receive consecutive `"user"` turns or an assistant-tailed history.
/// Never merges across a `NodeRole::Tool` boundary so `tool_use` -> `tool_result` pairs stay intact.
#[cfg(test)]
pub(crate) fn enforce_role_alternation(history: Vec<NodeRecord>) -> Vec<NodeRecord> {
    enforce_role_alternation_with(history, false)
}

fn assistant_has_tool_calls(node: &NodeRecord) -> bool {
    node.role == NodeRole::Assistant
        && !crate::replay_policy::parse_turn_wire_meta(node.provider_meta_json.as_deref())
            .tool_calls
            .is_empty()
}

/// [`enforce_role_alternation`], optionally keeping a trailing assistant turn: resuming a
/// paused turn (Anthropic `pause_turn`) sends that turn back as-is so the model continues it.
pub(crate) fn enforce_role_alternation_with(
    history: Vec<NodeRecord>,
    keep_assistant_tail: bool,
) -> Vec<NodeRecord> {
    let mut out: Vec<NodeRecord> = Vec::with_capacity(history.len());
    for node in history {
        let Some(side) = replay_role(node.role) else {
            out.push(node);
            continue;
        };
        if let Some(prev) = out.last_mut()
            && replay_role(prev.role) == Some(side)
            && !(!side && (assistant_has_tool_calls(prev) || assistant_has_tool_calls(&node)))
        {
            if prev.role == NodeRole::CompactionSummary && node.role == NodeRole::User {
                prev.content = format!(
                    "[Earlier conversation summary]\n{}\n\n{}",
                    prev.content, node.content
                );
                prev.role = NodeRole::User;
            } else {
                prev.content.push_str("\n\n");
                prev.content.push_str(&node.content);
            }
            merge_node_attachments(prev, &node);
            continue;
        }
        out.push(node);
    }
    while !keep_assistant_tail
        && out
            .last()
            .is_some_and(|n| replay_role(n.role) == Some(false))
    {
        out.pop();
    }
    out
}

/// Finds the split index in `regular` preserving up to `keep_recent_tokens` at the tail while
/// never separating an assistant `tool_calls` turn from its paired `NodeRole::Tool` results.
#[must_use]
pub(crate) fn split_branch_by_keep_tokens(
    regular: &[&NodeRecord],
    keep_recent_tokens: u64,
) -> Option<usize> {
    if regular.len() <= 2 {
        return None;
    }
    let mut kept_tokens = 0_u64;
    let mut split_idx = regular.len().saturating_sub(2);
    for idx in (1..regular.len()).rev() {
        let node = regular[idx];
        let tok =
            estimate_tokens_for_text(&node.content).saturating_add(replayed_meta_tokens(node));
        if kept_tokens > 0 && kept_tokens.saturating_add(tok) > keep_recent_tokens {
            break;
        }
        kept_tokens = kept_tokens.saturating_add(tok);
        split_idx = idx;
    }
    // Snap backward past any leading `NodeRole::Tool` so tool results stay paired with their call.
    while split_idx > 1 && regular[split_idx].role == NodeRole::Tool {
        split_idx -= 1;
    }
    (split_idx >= 1 && split_idx < regular.len()).then_some(split_idx)
}

/// Creates a hierarchical, reversible `CompactionSummary` DAG node retaining `keep_recent_tokens`
/// verbatim and recording full provenance (`summary_level`, `child_summary_ids`, `covered_span`,
/// `touched_files`, `blob_refs`).
pub(crate) fn create_hierarchical_compaction(
    storage: &StorageHandle,
    thread_id: &str,
    branch: &[NodeRecord],
    keep_recent_tokens: u64,
    custom_summary_text: Option<&str>,
) -> BistreResult<NodeRecord> {
    let regular: Vec<&NodeRecord> = branch
        .iter()
        .filter(|n| n.role != NodeRole::CompactionSummary)
        .collect();
    let split_idx = split_branch_by_keep_tokens(&regular, keep_recent_tokens).ok_or_else(|| {
        BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "not_enough_messages_to_compact",
        )
    })?;
    let to_compact = &regular[..split_idx];
    let first_kept = regular[split_idx];
    let parent_id = branch.last().map(|n| n.id.clone());

    let prior_summaries: Vec<&NodeRecord> = branch
        .iter()
        .filter(|n| n.role == NodeRole::CompactionSummary)
        .collect();
    let max_prior_level = prior_summaries
        .iter()
        .filter_map(|s| {
            serde_json::from_str::<Value>(s.provider_meta_json.as_deref()?)
                .ok()?
                .get("summary_level")?
                .as_u64()
        })
        .max()
        .unwrap_or(0);
    let summary_level = max_prior_level.saturating_add(1);
    let child_summary_ids: Vec<String> = prior_summaries.iter().map(|s| s.id.clone()).collect();
    let (touched_files, blob_refs) = extract_provenance_refs(to_compact);
    let first_id = to_compact.first().map_or("", |n| n.id.as_str());
    let last_id = to_compact.last().map_or("", |n| n.id.as_str());

    let base_body = custom_summary_text
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map_or_else(|| synthesize_local_summary(to_compact), str::to_owned);
    let summary_body = append_provenance_footer(
        base_body,
        to_compact.len(),
        first_id,
        last_id,
        &touched_files,
        &blob_refs,
    );

    let meta = json!({
        "compaction": true,
        "compacted_count": to_compact.len(),
        "first_kept_node_id": first_kept.id,
        "reversible": true,
        "summary_level": summary_level,
        "covered_span": [first_id, last_id],
        "child_summary_ids": child_summary_ids,
        "touched_files": touched_files,
        "blob_refs": blob_refs,
    })
    .to_string();

    storage.append_node(
        thread_id.to_owned(),
        parent_id,
        NodeRole::CompactionSummary,
        summary_body,
        Some(meta),
    )
}

fn extract_provenance_refs(nodes: &[&NodeRecord]) -> (Vec<String>, Vec<String>) {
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
        let meta = crate::replay_policy::parse_turn_wire_meta(node.provider_meta_json.as_deref());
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

fn append_provenance_footer(
    mut body: String,
    count: usize,
    first_id: &str,
    last_id: &str,
    touched_files: &[String],
    blob_refs: &[String],
) -> String {
    if body.contains("[provenance:") {
        return body;
    }
    let mut parts = vec![format!("covered={count} msgs ({first_id}..{last_id})")];
    if !touched_files.is_empty() {
        parts.push(format!("files={}", touched_files.join(", ")));
    }
    if !blob_refs.is_empty() {
        parts.push(format!("blobs={}", blob_refs.join(", ")));
    }
    parts.push("recall via history_search/history_open".to_owned());
    body.push_str("\n\n[provenance: ");
    body.push_str(&parts.join(" | "));
    body.push(']');
    body
}

/// Creates a deterministic local reversible `CompactionSummary` DAG node without deleting prior nodes.
pub(crate) fn create_reversible_compaction(
    storage: &StorageHandle,
    thread_id: &str,
    branch: &[NodeRecord],
    keep_recent_turns: usize,
    custom_summary_text: Option<&str>,
) -> BistreResult<NodeRecord> {
    let regular: Vec<&NodeRecord> = branch
        .iter()
        .filter(|n| n.role != NodeRole::CompactionSummary)
        .collect();
    if regular.len() <= keep_recent_turns.max(2) {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "not_enough_messages_to_compact",
        ));
    }

    let split_idx = regular.len().saturating_sub(keep_recent_turns.max(2));
    let to_compact = &regular[..split_idx];
    let first_kept = regular[split_idx];
    let parent_id = branch.last().map(|n| n.id.clone());
    let (touched_files, blob_refs) = extract_provenance_refs(to_compact);
    let first_id = to_compact.first().map_or("", |n| n.id.as_str());
    let last_id = to_compact.last().map_or("", |n| n.id.as_str());

    let base_body = custom_summary_text
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map_or_else(|| synthesize_local_summary(to_compact), str::to_owned);
    let summary_body = append_provenance_footer(
        base_body,
        to_compact.len(),
        first_id,
        last_id,
        &touched_files,
        &blob_refs,
    );

    let meta = json!({
        "compaction": true,
        "compacted_count": to_compact.len(),
        "first_kept_node_id": first_kept.id,
        "reversible": true,
        "summary_level": 1,
        "covered_span": [first_id, last_id],
        "touched_files": touched_files,
        "blob_refs": blob_refs,
    })
    .to_string();

    storage.append_node(
        thread_id.to_owned(),
        parent_id,
        NodeRole::CompactionSummary,
        summary_body,
        Some(meta),
    )
}

/// Reverts a reversible `CompactionSummary` node, restoring 100% of original history cleanly.
pub(crate) fn undo_compaction(
    storage: &StorageHandle,
    thread_id: &str,
    compaction_node_id: &str,
) -> BistreResult<()> {
    let nodes = storage.list_nodes(thread_id)?;
    let is_summary = nodes
        .iter()
        .any(|n| n.id == compaction_node_id && n.role == NodeRole::CompactionSummary);
    if !is_summary {
        return Err(BistreError::with_detail(
            DiagnosticKey::StorageNotFound,
            "not_a_compaction_node",
        ));
    }
    storage.delete_node(thread_id.to_owned(), compaction_node_id.to_owned())
}

/// Deterministic Level-3 extractive fallback summary (guaranteed convergence without an LLM):
/// preserves the opening user objective, latest user instructions, touched files, and final
/// assistant conclusion while staying within ~1,500 tokens.
pub(crate) fn synthesize_local_summary(nodes: &[&NodeRecord]) -> String {
    let mut lines = vec![format!(
        "Context summary ({} earlier messages condensed; original history preserved locally):",
        nodes.len()
    )];
    let clip = |s: &str, max: usize| -> String {
        s.split_whitespace()
            .collect::<Vec<_>>()
            .join(" ")
            .chars()
            .take(max)
            .collect()
    };
    if let Some(first_user) = nodes.iter().find(|n| n.role == NodeRole::User) {
        lines.push(format!(
            "- Initial request: {}",
            clip(&first_user.content, 260)
        ));
    }
    let recent_window = nodes.iter().rev().take(10).collect::<Vec<_>>();
    for node in recent_window.into_iter().rev() {
        let speaker = match node.role {
            NodeRole::User => "User",
            NodeRole::Assistant => "Assistant",
            NodeRole::Tool => "Tool",
            NodeRole::System => "System",
            NodeRole::CompactionSummary => "Summary",
        };
        let snippet = clip(&node.content, 180);
        if !snippet.is_empty() {
            lines.push(format!("- {speaker} ({}): {snippet}", node.id));
        }
    }
    lines.join("\n")
}

/// Returns the set of node IDs whose image attachments should remain attached on replay,
/// keeping at most `max_recent_images` most-recent image-bearing user/tool turns so long
/// multimodal chats do not exhaust context windows.
#[must_use]
pub(crate) fn plan_image_retention(
    history: &[NodeRecord],
    max_recent_images: usize,
) -> std::collections::HashSet<String> {
    let mut keep = std::collections::HashSet::new();
    if max_recent_images == 0 {
        return keep;
    }
    for node in history.iter().rev() {
        let has_image = node
            .provider_meta_json
            .as_deref()
            .and_then(|raw| serde_json::from_str::<Value>(raw).ok())
            .and_then(|v| v.get("attachments")?.as_array().cloned())
            .is_some_and(|arr| {
                arr.iter().any(|a| {
                    a.get("mime_type")
                        .and_then(Value::as_str)
                        .is_some_and(|m| m.starts_with("image/"))
                })
            });
        if has_image {
            keep.insert(node.id.clone());
            if keep.len() >= max_recent_images {
                break;
            }
        }
    }
    keep
}

/// Performs one-shot overflow recovery by compacting the active branch into a hierarchical
/// summary node (falling back to reversible turn compaction) and emitting `NodeCommitted`.
pub(crate) fn recover_overflow_compaction(
    storage: &StorageHandle,
    events_tx: &tokio::sync::broadcast::Sender<bistre_protocol::EngineEvent>,
    thread_id: &str,
    parent_id: &str,
) -> BistreResult<Option<String>> {
    let branch = storage.list_branch(thread_id, parent_id)?;
    let recovered = create_hierarchical_compaction(
        storage,
        thread_id,
        &branch,
        DEFAULT_KEEP_RECENT_TOKENS,
        None,
    )
    .or_else(|_| create_reversible_compaction(storage, thread_id, &branch, 4, None));
    match recovered {
        Ok(summary) => {
            let id = summary.id.clone();
            let ev = bistre_protocol::EngineEvent::NodeCommitted { node: summary };
            crate::events::emit_logged(storage, events_tx, Some(thread_id.to_owned()), ev);
            Ok(Some(id))
        }
        Err(err) => {
            tracing::warn!(
                key = err.key.as_key(),
                "overflow recovery compaction could not shrink branch"
            );
            Ok(None)
        }
    }
}

#[cfg(test)]
#[path = "compaction_tests.rs"]
mod tests;
