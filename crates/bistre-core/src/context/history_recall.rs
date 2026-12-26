//! Lossless recall after compaction: a summary stands in for earlier messages in the prompt,
//! but every message stays saved. Two read-only tools let the model search the condensed
//! messages (`history_search`) and open any saved message of the branch in full
//! (`history_open`), so nothing a summary left out is lost (Spec 04, ADR-0005).

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, NodeRecord, NodeRole, TrustPreset,
};
use bistre_storage::{ScopedHistoryQuery, StorageHandle};
use serde_json::{Value, json};

use crate::{
    agent_tools::{ActiveToolCatalog, ToolPermission},
    tools::ToolExecutionOutput,
};

/// Searches the messages the latest summary condensed.
pub(crate) const SEARCH: &str = "history_search";
/// Opens one saved message of the branch in full, in parts.
pub(crate) const OPEN: &str = "history_open";

const MAX_QUERY_CHARS: usize = 200;
const MAX_MATCHES: usize = 20;
const SNIPPET_CHARS: usize = 240;
const MAX_OPEN_CHARS: usize = 8_000;
const MAX_STEP_LABEL_CHARS: usize = 80;

/// Returns `true` when `node` represents condensed, folded, spilled, or masked history.
#[must_use]
pub(crate) fn is_condensed_node(n: &NodeRecord) -> bool {
    let is_fold_meta = n.provider_meta_json.as_deref().is_some_and(|raw| {
        raw.contains("\"branch_fold\"")
            && match serde_json::from_str::<Value>(raw) {
                Ok(v) => v.get("branch_fold").and_then(Value::as_bool) == Some(true),
                Err(_) => false,
            }
    });
    is_fold_meta
        || n.content.contains("[Folded ")
        || n.content.contains("[tool output masked;")
        || n.content.contains("[tool output spilled:")
        || n.content.contains("[omitted")
        || n.content.contains("[masked")
        || n.content.contains("[trimmed")
}

/// Returns `true` when any node in `history` is condensed, folded, spilled, or masked.
#[must_use]
pub(crate) fn has_condensed_history(history: &[NodeRecord]) -> bool {
    history.iter().any(is_condensed_node)
}

/// Adds both tools strictly at the deterministic tail of `canonical_schemas` whenever
/// any message in `history` is condensed, masked, compacted, or trimmed and tools are on.
pub(crate) fn offer(catalog: &mut ActiveToolCatalog, history: &[NodeRecord]) {
    if catalog.trust_preset == TrustPreset::Off || !has_condensed_history(history) {
        return;
    }
    for (name, schema) in [(OPEN, open_schema()), (SEARCH, search_schema())] {
        if catalog.permissions.get(name) == Some(&ToolPermission::Off)
            || catalog
                .canonical_schemas
                .iter()
                .any(|s| s.get("name").and_then(Value::as_str) == Some(name))
        {
            continue;
        }
        catalog.canonical_schemas.push(schema);
    }
}

fn search_schema() -> Value {
    let desc = format!(
        "Search the earlier messages of this chat that a summary condensed; their full text is still saved. Defaults strictly to this chat; set cross_thread=true to explicitly recall non-private chats in the same workspace. Returns up to {MAX_MATCHES} matches with message ids for {OPEN}."
    );
    let params = crate::tools::parse_schema(
        r#"{"type":"object","properties":{"query":{"type":"string","description":"Words to find."},"cross_thread":{"type":"boolean","description":"Optional explicit opt-in to search other non-private chats in the same workspace (default false)."}},"required":["query"]}"#,
    );
    json!({ "name": SEARCH, "description": desc, "parameters": params })
}

fn open_schema() -> Value {
    let desc = format!(
        "Open one saved message of this chat in full by its id (from {SEARCH}). Long messages come in parts of {MAX_OPEN_CHARS} characters; pass the offset the last part names to read on."
    );
    let params = crate::tools::parse_schema(
        r#"{"type":"object","properties":{"id":{"type":"string"},"offset":{"type":"integer","minimum":0}},"required":["id"]}"#,
    );
    json!({ "name": OPEN, "description": desc, "parameters": params })
}

/// Runs `history_search` or `history_open` on the chat's active branch.
pub(crate) fn dispatch(
    storage: &StorageHandle,
    thread_id: &str,
    tool_name: &str,
    args: &Value,
) -> BistreResult<ToolExecutionOutput> {
    let (branch, pin, workspace_id) = active_branch(storage, thread_id)?;
    let (summary, output_text) = match tool_name {
        SEARCH => search(
            storage,
            thread_id,
            &workspace_id,
            &branch,
            pin.as_deref(),
            args,
        )?,
        OPEN => open(&branch, pin.as_deref(), args)?,
        _ => {
            return Err(crate::tool_spill::err_invalid("unknown_tool"));
        }
    };
    Ok(ToolExecutionOutput::readonly(tool_name, summary, output_text).already_framed())
}

/// The branch ending at the chat's active head (a run's tool results extend it), filtered for
/// user-excluded messages (fail closed), the context-start pin, and the thread workspace ID.
fn active_branch(
    storage: &StorageHandle,
    thread_id: &str,
) -> BistreResult<(Vec<NodeRecord>, Option<String>, String)> {
    let thread = storage
        .get_thread(thread_id)?
        .ok_or_else(|| crate::tool_spill::err_not_found("no_messages"))?;
    let head = thread
        .active_head_node_id
        .ok_or_else(|| crate::tool_spill::err_not_found("no_messages"))?;
    let workspace_id = thread.workspace_id;
    let excluded = crate::context_exclusion::load(storage, thread_id)?;
    let raw_branch = if let Ok(head_id) = bistre_protocol::NodeId::parse(&head) {
        let dag = storage.load_thread_dag(thread_id)?;
        if dag.get(&head_id).is_some() {
            let unfolded = bistre_protocol::dag::unfold_branch(&dag, &head_id)?;
            bistre_protocol::dag::project_dag_nodes_to_records(&unfolded)
        } else {
            storage.list_branch(thread_id, &head)?
        }
    } else {
        storage.list_branch(thread_id, &head)?
    };
    let branch = crate::context_exclusion::apply(raw_branch, &excluded);
    let pin = storage.get_kv_meta(&format!("thread_context_start:{thread_id}"))?;
    Ok((branch, pin, workspace_id))
}

fn match_row(node: &NodeRecord, text: &str, summary_id: Option<&str>) -> Value {
    let mut row = json!({ "id": node.id, "role": node.role.as_str(), "text": text });
    if let (Some(sid), Some(obj)) = (summary_id, row.as_object_mut()) {
        obj.insert("summary_id".to_owned(), json!(sid));
    }
    row
}

fn sanitize_non_neg(v: f64) -> f64 {
    if v.is_finite() && v > 0.0 { v } else { 0.0 }
}

/// Signal-density ranking formula for recalled history snippets:
/// `(rel.powf(1.15) * (salience + 1.0)) / (tokens + 4.0).log2()`.
#[must_use]
pub(crate) fn recall_signal_density(rel: f64, salience: f64, tokens: f64) -> f64 {
    let r = sanitize_non_neg(rel);
    let s = sanitize_non_neg(salience);
    let t = sanitize_non_neg(tokens);
    (r.powf(1.15) * (s + 1.0)) / (t + 4.0).log2()
}

fn score_recalled_candidate(
    node: &NodeRecord,
    snip: &str,
    query_lower: &str,
    words: &[String],
    fts_hit: bool,
) -> f64 {
    let snip_lower = snip.to_lowercase();
    let matched = words
        .iter()
        .filter(|w| snip_lower.contains(w.as_str()))
        .count();
    let denom = u32::try_from(words.len().max(1)).map_or(1.0, f64::from);
    let rel = 1.0
        + u32::try_from(matched).map_or(0.0, f64::from) / denom
        + if !query_lower.is_empty() && snip_lower.contains(query_lower) {
            0.5
        } else {
            0.0
        }
        + if fts_hit { 0.25 } else { 0.0 };
    let salience = 1.0;
    let tokens = u32::try_from(crate::tokenizer::count_tokens(snip).min(u64::from(u32::MAX)))
        .map_or(0.0, f64::from);
    let len_hint = u32::try_from(node.content.chars().count().min(16_384)).map_or(0.0, f64::from);
    recall_signal_density(rel, salience, tokens + (len_hint / 128.0))
}

fn unwrap_tool_content(node: &NodeRecord) -> (Option<String>, String) {
    if node.role != NodeRole::Tool {
        return (None, node.content.clone());
    }
    match crate::tools::untrusted::unwrap_untrusted_envelopes(&node.content, "history_tool") {
        Some((src, plain)) => (Some(src), plain),
        None => (Some("history_tool".to_owned()), node.content.clone()),
    }
}

fn bounded_searchable_text(node: &NodeRecord) -> (Option<String>, String) {
    let (source, plain) = unwrap_tool_content(node);
    // Index/recall strictly bounded tool names, file paths, and summaries; never raw write/edit bodies.
    if node.role == NodeRole::Tool
        && let Some(raw) = node.provider_meta_json.as_deref()
        && let Some(meta) = crate::events::ok_or_log(serde_json::from_str::<Value>(raw), |err| {
            tracing::trace!(error = %err, "ignoring malformed tool_result metadata");
        })
        && let Some(name) = meta.pointer("/tool_result/name").and_then(Value::as_str)
        && matches!(name, "write" | "edit" | "write_file" | "edit_file")
    {
        let first_line = plain
            .lines()
            .map(str::trim)
            .find(|l| !l.is_empty())
            .unwrap_or("file updated");
        return (
            source,
            format!(
                "[{name}] {}",
                first_line.chars().take(SNIPPET_CHARS).collect::<String>()
            ),
        );
    }
    (source, plain)
}

fn format_recalled_snippet(source: Option<&str>, snip: &str) -> String {
    match source {
        Some(src) => crate::tools::untrusted::wrap_untrusted(src, snip),
        None => snip.to_owned(),
    }
}

fn first_match_char_index(lower: &str, words: &[String]) -> usize {
    words
        .iter()
        .filter_map(|w| lower.find(w.as_str()))
        .min()
        .and_then(|byte| lower.get(..byte))
        .map_or(0, |prefix| prefix.chars().count())
}

fn collect_ranked_matches(
    storage: &StorageHandle,
    scope: &ScopedHistoryQuery<'_>,
    condensed: &[NodeRecord],
    query: &str,
    words: &[String],
) -> Vec<(f64, usize, Value)> {
    let query_lower = query.trim().to_lowercase();
    let by_id: std::collections::HashMap<&str, (usize, &NodeRecord)> = condensed
        .iter()
        .enumerate()
        .map(|(i, n)| (n.id.as_str(), (i, n)))
        .collect();
    let mut ranked = Vec::new();
    let mut seen = std::collections::HashSet::new();
    let fts_limit = u32::try_from(MAX_MATCHES * 4).unwrap_or(80);
    match storage.search_nodes_scoped(query.trim(), scope, fts_limit) {
        Ok(fts_hits) => {
            for (hit_idx, hit) in fts_hits.into_iter().enumerate() {
                if let Some(&(pos, node)) = by_id.get(hit.node_id.as_str()) {
                    let (source, text) = bounded_searchable_text(node);
                    let lower = text.to_lowercase();
                    if words.iter().any(|w| lower.contains(w.as_str()))
                        && seen.insert(node.id.clone())
                    {
                        let plain_snip = if node.role == NodeRole::Tool {
                            snippet(&text, first_match_char_index(&lower, words))
                        } else if text.len() == node.content.len() {
                            hit.snippet
                        } else {
                            text
                        };
                        let rank_score =
                            score_recalled_candidate(node, &plain_snip, &query_lower, words, true);
                        let framed = format_recalled_snippet(source.as_deref(), &plain_snip);
                        ranked.push((rank_score, pos, match_row(node, &framed, None)));
                    }
                } else if scope.allow_cross_thread
                    && hit.thread_id != scope.thread_id
                    && seen.insert(hit.node_id.clone())
                {
                    let text = if hit.role == NodeRole::Tool {
                        crate::tools::untrusted::rewrap_untrusted_snippet(
                            &hit.snippet,
                            "history_tool",
                        )
                    } else {
                        hit.snippet
                    };
                    let row = json!({
                        "id": hit.node_id,
                        "thread_id": hit.thread_id,
                        "role": hit.role.as_str(),
                        "text": text,
                    });
                    let rank_idx = f64::from(u32::try_from(hit_idx).unwrap_or(u32::MAX));
                    ranked.push((1.0 / (1.0 + rank_idx), 0, row));
                }
            }
        }
        Err(err) => crate::events::warn_err(
            &err,
            "history_search scoped FTS lookup failed; scanning branch",
        ),
    }
    for (pos, node) in condensed.iter().enumerate() {
        let (source, text) = bounded_searchable_text(node);
        let lower = text.to_lowercase();
        if seen.contains(node.id.as_str()) || !words.iter().all(|w| lower.contains(w.as_str())) {
            continue;
        }
        let plain_snip = snippet(&text, first_match_char_index(&lower, words));
        let rank_score = score_recalled_candidate(node, &plain_snip, &query_lower, words, false);
        let framed = format_recalled_snippet(source.as_deref(), &plain_snip);
        ranked.push((rank_score, pos, match_row(node, &framed, None)));
    }
    bistre_protocol::sort_by_thin(&mut ranked, &mut |a, b| {
        b.0.total_cmp(&a.0).then_with(|| b.1.cmp(&a.1))
    });
    ranked
}

fn search(
    storage: &StorageHandle,
    thread_id: &str,
    workspace_id: &str,
    branch: &[NodeRecord],
    pin: Option<&str>,
    args: &Value,
) -> BistreResult<(String, String)> {
    let query: String = args
        .get("query")
        .and_then(Value::as_str)
        .unwrap_or_default()
        .chars()
        .take(MAX_QUERY_CHARS)
        .collect();
    let allow_cross_thread = args
        .get("cross_thread")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let words: Vec<String> = query
        .trim()
        .to_lowercase()
        .split_whitespace()
        .map(str::to_owned)
        .collect();
    if words.is_empty() {
        return Err(crate::tool_spill::err_invalid("empty_query"));
    }
    let condensed = crate::compaction::from_pin(branch, pin);
    let scope = ScopedHistoryQuery {
        thread_id,
        allow_cross_thread,
        workspace_id: allow_cross_thread.then_some(workspace_id),
    };
    let ranked = collect_ranked_matches(storage, &scope, condensed, &query, &words);
    let more = ranked.len() > MAX_MATCHES;
    let matches: Vec<Value> = ranked
        .into_iter()
        .take(MAX_MATCHES)
        .map(|(_, _, row)| row)
        .collect();
    let label = query.trim().chars().take(MAX_STEP_LABEL_CHARS).collect();
    Ok((
        label,
        json!({ "matches": matches, "more": more }).to_string(),
    ))
}

/// About [`SNIPPET_CHARS`] characters around character `at`, whitespace folded.
fn snippet(text: &str, at: usize) -> String {
    let start = at.saturating_sub(SNIPPET_CHARS / 3);
    let piece: String = text.chars().skip(start).take(SNIPPET_CHARS).collect();
    piece.split_whitespace().collect::<Vec<_>>().join(" ")
}

fn open(branch: &[NodeRecord], pin: Option<&str>, args: &Value) -> BistreResult<(String, String)> {
    let id = args
        .get("id")
        .and_then(Value::as_str)
        .ok_or_else(|| BistreError::new(DiagnosticKey::InvalidInput))?;
    let start = pin
        .and_then(|p| branch.iter().position(|n| n.id == p))
        .unwrap_or(0);
    let node = branch
        .get(start..)
        .unwrap_or_default()
        .iter()
        .find(|n| n.id == id)
        .ok_or_else(|| crate::tool_spill::err_not_found("not_in_chat"))?;
    let bad_offset = || crate::tool_spill::err_invalid("bad_offset");
    let offset = match args.get("offset") {
        None | Some(Value::Null) => 0,
        Some(v) => usize::try_from(v.as_u64().ok_or_else(bad_offset)?).map_err(|_| bad_offset())?,
    };
    let (tool_source, plain) = unwrap_tool_content(node);
    let total = plain.chars().count();
    if offset > total || (offset == total && offset > 0) {
        return Err(crate::tool_spill::err_invalid("offset_past_end"));
    }
    let slice: String = plain.chars().skip(offset).take(MAX_OPEN_CHARS).collect();
    let mut part = format_recalled_snippet(tool_source.as_deref(), &slice);
    let next = offset.saturating_add(MAX_OPEN_CHARS);
    if next < total {
        part = format!(
            "{part}\n\n[{} more characters; call {OPEN} with \"offset\": {next}]",
            total - next
        );
    }
    let label = plain
        .lines()
        .map(str::trim)
        .find(|l| !l.is_empty())
        .unwrap_or_default()
        .chars()
        .take(MAX_STEP_LABEL_CHARS)
        .collect();
    Ok((label, part))
}

#[cfg(test)]
#[path = "../tests/history_recall_tests.rs"]
mod tests;
