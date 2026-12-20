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

mod tool_compaction;
mod turn_groups;

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, NodeRecord, NodeRole};
use bistre_storage::StorageHandle;
use serde_json::{Value, json};

use crate::tokenizer::{count_node_tokens, count_tokens};
pub use tool_compaction::{
    TurnToolCompactionPolicy, compact_tool_outputs_for_turn, compact_tool_outputs_with_policy,
};
#[cfg(test)]
pub(crate) use tool_compaction::{cache_break_even_allows, compact_tool_outputs_quantized};
use tool_compaction::{evict_superseded_reads_for_summary, read_header_path};
#[cfg(test)]
pub(crate) use turn_groups::enforce_role_alternation;
pub(crate) use turn_groups::{
    CompactionPolicy, DEFAULT_MIN_RECENT_TURN_GROUPS, enforce_role_alternation_with,
    partition_atomic_turn_groups, split_branch_with_policy,
};

/// Exact offline BPE token count (`o200k_base` default) for compaction and prompt budgets.
pub(crate) fn estimate_tokens_for_text(text: &str) -> u64 {
    count_tokens(text)
}

/// Exact offline BPE token count (`o200k_base` universal tokenizer).
pub(crate) fn estimate_tokens_for_model(text: &str, _model_id: Option<&str>) -> u64 {
    count_tokens(text)
}

/// Counts total context tokens across system prompt and active branch history using the
/// universal embedded BPE tokenizer.
pub(crate) fn estimate_branch_tokens_for_model(
    system_prompt: &str,
    history: &[NodeRecord],
    _model_id: Option<&str>,
) -> u64 {
    let mut total = count_tokens(system_prompt);
    for node in history {
        total = total.saturating_add(count_node_tokens(node, replayed_meta_tokens));
    }
    total
}

/// What replay sends besides the text: tool calls (name + arguments), a tool result's
/// output, and reasoning blocks (their text, or their opaque payload, which the provider counts
/// too). Over-counting an opaque payload only makes compaction start a little early.
fn replayed_meta_tokens(node: &NodeRecord) -> u64 {
    let meta = crate::replay_policy::parse_turn_wire_meta(node.provider_meta_json.as_deref());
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

fn parse_meta_json(raw: Option<&str>) -> Option<Value> {
    let Ok(v) = serde_json::from_str::<Value>(raw?) else {
        return None;
    };
    Some(v)
}

/// Projects raw branch ancestry into the effective prompt window, honoring:
/// 1. Any user-pinned **Fixed Context Start** node (`pinned_start_node_id`), AND
/// 2. The latest active `NodeRole::CompactionSummary` node (preserving any pinned start prefix
///    before `covered_span[0]` + `[CompactionSummary]` + kept suffix).
pub fn project_effective_history(
    branch: &[NodeRecord],
    pinned_start_node_id: Option<&str>,
) -> Vec<NodeRecord> {
    let start_slice = from_pin(branch, pinned_start_node_id);
    let Some((summary_pos, kept_pos, cover_start)) = latest_summary_split(start_slice) else {
        return start_slice.to_vec();
    };
    let Some(summary) = start_slice.get(summary_pos) else {
        return start_slice.to_vec();
    };
    let mut effective = Vec::new();
    if cover_start > 0 {
        effective.extend(
            start_slice
                .get(..cover_start)
                .unwrap_or_default()
                .iter()
                .filter(|n| n.role != NodeRole::CompactionSummary)
                .cloned(),
        );
    }
    effective.push(summary.clone());
    effective.extend(
        start_slice
            .get(kept_pos..)
            .unwrap_or_default()
            .iter()
            .filter(|n| n.role != NodeRole::CompactionSummary)
            .cloned(),
    );
    effective
}

/// The messages the latest summary stands in for: on the branch from the context-start pin,
/// every message in the compacted span before the summary's first kept one. Their full text
/// stays saved; the prompt carries only the summary. Empty when nothing is condensed.
pub(crate) fn condensed_messages(
    branch: &[NodeRecord],
    pinned_start_node_id: Option<&str>,
) -> Vec<NodeRecord> {
    let start_slice = from_pin(branch, pinned_start_node_id);
    let Some((_, kept_pos, cover_start)) = latest_summary_split(start_slice) else {
        return Vec::new();
    };
    let span = start_slice.get(cover_start..kept_pos).unwrap_or_default();
    span.iter()
        .filter(|n| n.role != NodeRole::CompactionSummary)
        .cloned()
        .collect()
}

/// Whether a summary is active in the history about to be sent. Role alternation may have merged
/// it with an adjacent user message, so its `compaction` mark counts as well as its role.
pub(crate) fn history_opens_with_summary(history: &[NodeRecord]) -> bool {
    history.iter().any(|n| {
        n.role == NodeRole::CompactionSummary
            || parse_meta_json(n.provider_meta_json.as_deref())
                .is_some_and(|v| v.get("compaction") == Some(&Value::Bool(true)))
    })
}

fn from_pin<'a>(branch: &'a [NodeRecord], pinned_start_node_id: Option<&str>) -> &'a [NodeRecord] {
    pinned_start_node_id
        .and_then(|pin| branch.iter().position(|n| n.id == pin))
        .and_then(|pos| branch.get(pos..))
        .unwrap_or(branch)
}

/// Returns `(summary_pos, kept_pos, cover_start)` inside `nodes`. `cover_start > 0` when a
/// Fixed Context Start pin was preserved verbatim before `covered_span[0]`.
fn latest_summary_split(nodes: &[NodeRecord]) -> Option<(usize, usize, usize)> {
    let summary_pos = nodes
        .iter()
        .rposition(|n| n.role == NodeRole::CompactionSummary)?;
    let meta = parse_meta_json(nodes.get(summary_pos)?.provider_meta_json.as_deref());
    let kept_pos = meta
        .as_ref()
        .and_then(|v| v.get("first_kept_node_id").and_then(Value::as_str))
        .and_then(|kept_id| nodes.iter().position(|n| n.id == kept_id))
        .unwrap_or(summary_pos + 1);
    let has_pin_marker = meta
        .as_ref()
        .and_then(|v| v.get("pinned_start_node_id").and_then(Value::as_str))
        .is_some();
    let cover_start = if has_pin_marker {
        meta.as_ref()
            .and_then(|v| v.get("covered_span")?.as_array()?.first()?.as_str())
            .and_then(|first_id| nodes.get(..kept_pos)?.iter().position(|n| n.id == first_id))
            .unwrap_or(0)
    } else {
        0
    };
    Some((summary_pos, kept_pos, cover_start))
}

/// Default token budget retained verbatim at the tail during compaction.
pub(crate) const DEFAULT_KEEP_RECENT_TOKENS: u64 = 15_000;

/// Character budget for cross-provider reasoning handoff (head + tail, never opaque signatures).
pub(crate) const MAX_CROSS_PROVIDER_REASONING_CHARS: usize = 8_000;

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

fn prepare_compactable_slice<'a>(
    storage: &StorageHandle,
    thread_id: &str,
    branch: &'a [NodeRecord],
) -> BistreResult<(Option<String>, Vec<&'a NodeRecord>)> {
    let pin = storage.get_kv_meta(&format!("thread_context_start:{thread_id}"))?;
    let active = from_pin(branch, pin.as_deref());
    let regular: Vec<&NodeRecord> = active
        .iter()
        .filter(|n| n.role != NodeRole::CompactionSummary)
        .collect();
    if let Some(pin_id) = pin.as_deref()
        && regular.first().is_some_and(|n| n.id == pin_id)
    {
        let groups = partition_atomic_turn_groups(&regular);
        let after_pin = groups.first().map_or(1, |&(_, end)| end);
        return Ok((
            Some(pin_id.to_owned()),
            regular.get(after_pin..).unwrap_or_default().to_vec(),
        ));
    }
    Ok((None, regular))
}

struct CompactionCommit<'a> {
    storage: &'a StorageHandle,
    thread_id: &'a str,
    branch: &'a [NodeRecord],
    to_compact: &'a [&'a NodeRecord],
    first_kept_id: &'a str,
    pinned_start_id: Option<&'a str>,
    hierarchical: bool,
    custom_summary_text: Option<&'a str>,
}

fn commit_compaction_summary(args: &CompactionCommit<'_>) -> BistreResult<NodeRecord> {
    let parent_id = args.branch.last().map(|n| n.id.clone());
    let (summary_level, child_summary_ids) = if args.hierarchical {
        let prior: Vec<&NodeRecord> = args
            .branch
            .iter()
            .filter(|n| n.role == NodeRole::CompactionSummary)
            .collect();
        let max_level = prior
            .iter()
            .filter_map(|s| {
                parse_meta_json(s.provider_meta_json.as_deref())?
                    .get("summary_level")?
                    .as_u64()
            })
            .max()
            .unwrap_or(0);
        (
            max_level.saturating_add(1),
            prior.iter().map(|s| s.id.clone()).collect::<Vec<_>>(),
        )
    } else {
        (1, Vec::new())
    };
    let (touched_files, blob_refs) = extract_provenance_refs(args.to_compact);
    let first_id = args.to_compact.first().map_or("", |n| n.id.as_str());
    let last_id = args.to_compact.last().map_or("", |n| n.id.as_str());
    let custom = args
        .custom_summary_text
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let base_body = custom.map_or_else(
        || {
            let deduped = evict_superseded_reads_for_summary(args.to_compact);
            synthesize_local_summary(&deduped)
        },
        str::to_owned,
    );
    let recall_on = match args.storage.load_settings() {
        Ok(s) => s.trust_preset != bistre_protocol::TrustPreset::Off,
        Err(err) => {
            tracing::warn!(
                key = err.key.as_key(),
                "settings unreadable; omitting recall hint"
            );
            false
        }
    };
    let summary_body = append_provenance_footer(
        base_body,
        args.to_compact.len(),
        (first_id, last_id),
        &touched_files,
        &blob_refs,
        recall_on,
    );
    let mut meta = json!({
        "compaction": true,
        "compacted_count": args.to_compact.len(),
        "first_kept_node_id": args.first_kept_id,
        "reversible": true,
        "summary_level": summary_level,
        "covered_span": [first_id, last_id],
        "touched_files": touched_files,
        "blob_refs": blob_refs,
    });
    if let Some(obj) = meta.as_object_mut() {
        if args.hierarchical {
            obj.insert("child_summary_ids".to_owned(), json!(child_summary_ids));
        }
        if let Some(pin) = args.pinned_start_id {
            obj.insert("pinned_start_node_id".to_owned(), json!(pin));
        }
    }
    args.storage.append_node(
        args.thread_id.to_owned(),
        parent_id,
        NodeRole::CompactionSummary,
        summary_body,
        Some(meta.to_string()),
    )
}

/// Creates a hierarchical, reversible `CompactionSummary` DAG node honoring [`CompactionPolicy`],
/// atomic tool-call pairing, and any Fixed Context Start pin (`D4-3`).
pub(crate) fn create_hierarchical_compaction_with_policy(
    storage: &StorageHandle,
    thread_id: &str,
    branch: &[NodeRecord],
    policy: CompactionPolicy,
    custom_summary_text: Option<&str>,
) -> BistreResult<NodeRecord> {
    let (pin_id, regular) = prepare_compactable_slice(storage, thread_id, branch)?;
    let Some((to_compact, [first_kept, ..])) =
        split_branch_with_policy(&regular, policy).and_then(|i| regular.split_at_checked(i))
    else {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "not_enough_messages_to_compact",
        ));
    };
    commit_compaction_summary(&CompactionCommit {
        storage,
        thread_id,
        branch,
        to_compact,
        first_kept_id: &first_kept.id,
        pinned_start_id: pin_id.as_deref(),
        hierarchical: true,
        custom_summary_text,
    })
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
    let policy =
        CompactionPolicy::for_cache_ratio(keep_recent_tokens, DEFAULT_MIN_RECENT_TURN_GROUPS, 100);
    create_hierarchical_compaction_with_policy(
        storage,
        thread_id,
        branch,
        policy,
        custom_summary_text,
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

/// Creates a deterministic local reversible `CompactionSummary` DAG node without deleting prior
/// nodes, honoring atomic tool-call pairing and any Fixed Context Start pin.
pub(crate) fn create_reversible_compaction(
    storage: &StorageHandle,
    thread_id: &str,
    branch: &[NodeRecord],
    keep_recent_turns: usize,
    custom_summary_text: Option<&str>,
) -> BistreResult<NodeRecord> {
    let (pin_id, regular) = prepare_compactable_slice(storage, thread_id, branch)?;
    let groups = partition_atomic_turn_groups(&regular);
    let min_keep = keep_recent_turns.max(2);
    let mut kept_nodes = 0_usize;
    let mut split_group = groups.len();
    for (g_idx, &(start, end)) in groups.iter().enumerate().rev() {
        if kept_nodes >= min_keep {
            break;
        }
        kept_nodes = kept_nodes.saturating_add(end.saturating_sub(start));
        split_group = g_idx;
    }
    let split_idx = if split_group > 0 {
        groups.get(split_group).map_or(0, |&(s, _)| s)
    } else {
        0
    };
    let Some((to_compact, [first_kept, ..])) = (split_idx > 0)
        .then(|| regular.split_at_checked(split_idx))
        .flatten()
    else {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "not_enough_messages_to_compact",
        ));
    };
    commit_compaction_summary(&CompactionCommit {
        storage,
        thread_id,
        branch,
        to_compact,
        first_kept_id: &first_kept.id,
        pinned_start_id: pin_id.as_deref(),
        hierarchical: false,
        custom_summary_text,
    })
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
/// preserves user objectives, salient diagnostics/symbols, and source node IDs within ~1,500 tokens.
pub(crate) fn synthesize_local_summary(nodes: &[&NodeRecord]) -> String {
    crate::compaction_salience::synthesize_local_summary_evolved(nodes, 6_000)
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
    let mut image_ids: Vec<String> = Vec::new();
    for node in history {
        let has_image = parse_meta_json(node.provider_meta_json.as_deref())
            .and_then(|v| v.get("attachments")?.as_array().cloned())
            .is_some_and(|arr| {
                arr.iter().any(|a| {
                    let mime = a.get("mime_type").and_then(Value::as_str);
                    mime.is_some_and(|m| m.starts_with("image/"))
                })
            });
        if has_image {
            image_ids.push(node.id.clone());
        }
    }
    // F-11a: quantize eviction to 2-image batches (rounding up so `keep.len() <= max_recent_images`)
    // so alternating screenshot turns keep the prompt KV prefix byte-identical.
    let drop_count = if image_ids.len() <= max_recent_images {
        0
    } else if max_recent_images >= 4 {
        let excess = image_ids.len() - max_recent_images;
        excess.div_ceil(2).saturating_mul(2).min(image_ids.len())
    } else {
        image_ids.len() - max_recent_images
    };
    keep.extend(image_ids.into_iter().skip(drop_count));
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
    let keep = DEFAULT_KEEP_RECENT_TOKENS;
    let recovered = create_hierarchical_compaction(storage, thread_id, &branch, keep, None)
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
                "overflow compaction could not shrink branch"
            );
            Ok(None)
        }
    }
}

#[cfg(test)]
#[path = "compaction_tests.rs"]
mod tests;
