//! Lossless recall after compaction: a summary stands in for earlier messages in the prompt,
//! but every message stays saved. Two read-only tools let the model search the condensed
//! messages (`history_search`) and open any saved message of the branch in full
//! (`history_open`), so nothing a summary left out is lost (Spec 04, ADR-0005).

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, NodeRecord, NodeRole, ToolRiskTier, TrustPreset,
};
use bistre_storage::{ScopedHistoryQuery, StorageHandle};
use serde_json::{Value, json};

use crate::agent_tools::{ActiveToolCatalog, ToolPermission};
use crate::tools::ToolExecutionOutput;

/// Searches the messages the latest summary condensed.
pub(crate) const SEARCH: &str = "history_search";
/// Opens one saved message of the branch in full, in parts.
pub(crate) const OPEN: &str = "history_open";

const MAX_QUERY_CHARS: usize = 200;
const MAX_MATCHES: usize = 20;
const SNIPPET_CHARS: usize = 240;
const MAX_OPEN_CHARS: usize = 8_000;
const MAX_STEP_LABEL_CHARS: usize = 80;

/// Adds both tools, in name order, when the history about to be sent opens with a summary and
/// tools are on. A tool the user turned off stays out.
pub(crate) fn offer(catalog: &mut ActiveToolCatalog, history: &[NodeRecord]) {
    if catalog.trust_preset == TrustPreset::Off
        || !crate::compaction::history_opens_with_summary(history)
    {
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
        let at = catalog
            .canonical_schemas
            .partition_point(|s| s.get("name").and_then(Value::as_str) < Some(name));
        catalog.canonical_schemas.insert(at, schema);
    }
}

fn search_schema() -> Value {
    json!({
        "name": SEARCH,
        "description": format!("Search the earlier messages of this chat that a summary condensed; their full text is still saved. Defaults strictly to this chat; set cross_thread=true to explicitly recall non-private chats in the same workspace. Returns up to {MAX_MATCHES} matches with message ids for {OPEN}."),
        "parameters": {
            "type": "object",
            "properties": {
                "query": { "type": "string", "description": "Words to find." },
                "cross_thread": { "type": "boolean", "description": "Optional explicit opt-in to search other non-private chats in the same workspace (default false)." }
            },
            "required": ["query"]
        }
    })
}

fn open_schema() -> Value {
    json!({
        "name": OPEN,
        "description": format!("Open one saved message of this chat in full by its id (from {SEARCH}). Long messages come in parts of {MAX_OPEN_CHARS} characters; pass the offset the last part names to read on."),
        "parameters": {
            "type": "object",
            "properties": {
                "id": { "type": "string" },
                "offset": { "type": "integer", "minimum": 0 }
            },
            "required": ["id"]
        }
    })
}

/// Runs `history_search` or `history_open` on the chat's active branch.
pub(crate) fn dispatch(
    storage: &StorageHandle,
    thread_id: &str,
    tool_name: &str,
    args: &Value,
) -> BistreResult<ToolExecutionOutput> {
    let (branch, pin) = active_branch(storage, thread_id)?;
    let (summary, output_text) = match tool_name {
        SEARCH => search(storage, thread_id, &branch, pin.as_deref(), args)?,
        OPEN => open(&branch, pin.as_deref(), args)?,
        _ => {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "unknown_tool",
            ));
        }
    };
    Ok(ToolExecutionOutput {
        tool_name: tool_name.to_owned(),
        risk_tier: ToolRiskTier::Tier0ReadOnly,
        ok: true,
        summary,
        output_text,
        diff_text: None,
        checkpoint_id: None,
        duration_ms: 0,
        media_attachments: Vec::new(),
    })
}

/// The branch ending at the chat's active head (a run's tool results extend it), filtered for
/// user-excluded messages (fail closed), and the context-start pin.
fn active_branch(
    storage: &StorageHandle,
    thread_id: &str,
) -> BistreResult<(Vec<NodeRecord>, Option<String>)> {
    let head = storage
        .get_thread(thread_id)?
        .and_then(|t| t.active_head_node_id)
        .ok_or_else(|| BistreError::with_detail(DiagnosticKey::StorageNotFound, "no_messages"))?;
    let excluded = crate::context_exclusion::load(storage, thread_id)?;
    let branch = crate::context_exclusion::apply(storage.list_branch(thread_id, &head)?, &excluded);
    let pin = storage.get_kv_meta(&format!("thread_context_start:{thread_id}"))?;
    Ok((branch, pin))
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
    let salience = f64::from(crate::compaction_salience::score_salience_text(snip));
    let tokens = u32::try_from(crate::tokenizer::count_tokens(snip).min(u64::from(u32::MAX)))
        .map_or(0.0, f64::from);
    let len_hint = u32::try_from(node.content.chars().count().min(16_384)).map_or(0.0, f64::from);
    recall_signal_density(rel, salience, tokens + (len_hint / 128.0))
}

fn bounded_searchable_text(node: &NodeRecord) -> String {
    // Index/recall strictly bounded tool names, file paths, and summaries; never raw write/edit bodies.
    if node.role == NodeRole::Tool
        && let Some(meta) = node
            .provider_meta_json
            .as_deref()
            .and_then(|raw| serde_json::from_str::<Value>(raw).ok())
        && let Some(name) = meta.pointer("/tool_result/name").and_then(Value::as_str)
        && matches!(name, "write" | "edit" | "write_file" | "edit_file")
    {
        let first_line = node
            .content
            .lines()
            .map(str::trim)
            .find(|l| !l.is_empty())
            .unwrap_or("file updated");
        return format!(
            "[{name}] {}",
            first_line.chars().take(SNIPPET_CHARS).collect::<String>()
        );
    }
    node.content.clone()
}

fn collect_ranked_matches<'a>(
    storage: &StorageHandle,
    thread_id: &str,
    condensed: &'a [NodeRecord],
    query: &str,
    words: &[String],
    allow_cross_thread: bool,
    workspace_root: Option<&str>,
) -> Vec<(f64, usize, Value)> {
    let query_lower = query.trim().to_lowercase();
    let first_word = words.first().map_or("", String::as_str);
    let by_id: std::collections::HashMap<&str, (usize, &NodeRecord)> = condensed
        .iter()
        .enumerate()
        .map(|(i, n)| (n.id.as_str(), (i, n)))
        .collect();
    let mut ranked = Vec::new();
    let mut seen = std::collections::HashSet::new();
    let fts_limit = u32::try_from(MAX_MATCHES * 4).unwrap_or(80);
    let scope = ScopedHistoryQuery {
        thread_id,
        allow_cross_thread,
        workspace_root,
    };
    match storage.search_nodes_scoped(query.trim(), &scope, fts_limit) {
        Ok(fts_hits) => {
            for (hit_idx, hit) in fts_hits.into_iter().enumerate() {
                if let Some(&(pos, node)) = by_id.get(hit.node_id.as_str()) {
                    let text = bounded_searchable_text(node);
                    let lower = text.to_lowercase();
                    if words.iter().any(|w| lower.contains(w.as_str()))
                        && seen.insert(node.id.clone())
                    {
                        let snip = if text.len() != node.content.len() {
                            text
                        } else {
                            hit.snippet
                        };
                        let score =
                            score_recalled_candidate(node, &snip, &query_lower, words, true);
                        ranked.push((score, pos, match_row(node, &snip, None)));
                    }
                } else if allow_cross_thread
                    && hit.thread_id != thread_id
                    && seen.insert(hit.node_id.clone())
                {
                    let row = json!({
                        "id": hit.node_id,
                        "thread_id": hit.thread_id,
                        "role": hit.role.as_str(),
                        "text": hit.snippet,
                    });
                    ranked.push((1.0 / (1.0 + hit_idx as f64), 0, row));
                }
            }
        }
        Err(err) => tracing::warn!(
            key = err.key.as_key(),
            "history_search scoped FTS lookup failed; scanning branch"
        ),
    }
    for (pos, node) in condensed.iter().enumerate() {
        let text = bounded_searchable_text(node);
        let lower = text.to_lowercase();
        if seen.contains(node.id.as_str()) || !words.iter().all(|w| lower.contains(w.as_str())) {
            continue;
        }
        let at = lower
            .find(first_word)
            .and_then(|byte| lower.get(..byte))
            .map_or(0, |prefix| prefix.chars().count());
        let snip = snippet(&text, at);
        let score = score_recalled_candidate(node, &snip, &query_lower, words, false);
        ranked.push((score, pos, match_row(node, &snip, None)));
    }
    ranked.sort_by(|a, b| b.0.total_cmp(&a.0).then_with(|| b.1.cmp(&a.1)));
    ranked
}

fn search(
    storage: &StorageHandle,
    thread_id: &str,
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
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "empty_query",
        ));
    }
    let workspace_root = if allow_cross_thread {
        crate::projects::workspace_roots_for(storage, Some(thread_id))?
            .into_iter()
            .next()
            .map(|p| p.to_string_lossy().into_owned())
    } else {
        None
    };
    let condensed = crate::compaction::condensed_messages(branch, pin);
    let latest_summary_id = branch
        .iter()
        .rev()
        .find(|n| n.role == NodeRole::CompactionSummary)
        .map(|n| n.id.as_str());
    let ranked = collect_ranked_matches(
        storage,
        thread_id,
        &condensed,
        &query,
        &words,
        allow_cross_thread,
        workspace_root.as_deref(),
    );
    let more = ranked.len() > MAX_MATCHES;
    let matches: Vec<Value> = ranked
        .into_iter()
        .take(MAX_MATCHES)
        .map(|(_, _, mut row)| {
            if let (Some(sid), Some(obj)) = (latest_summary_id, row.as_object_mut())
                && !obj.contains_key("thread_id")
            {
                obj.insert("summary_id".to_owned(), json!(sid));
            }
            row
        })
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
        .ok_or_else(|| BistreError::with_detail(DiagnosticKey::StorageNotFound, "not_in_chat"))?;
    if node.role == NodeRole::CompactionSummary {
        let mut body = node.content.clone();
        if let Some(Ok(meta)) = node
            .provider_meta_json
            .as_deref()
            .map(serde_json::from_str::<Value>)
        {
            body.push_str("\n\n[summary_meta: ");
            body.push_str(&meta.to_string());
            body.push(']');
        }
        return Ok(("summary".to_owned(), body));
    }
    let bad_offset = || BistreError::with_detail(DiagnosticKey::InvalidInput, "bad_offset");
    let offset = match args.get("offset") {
        None | Some(Value::Null) => 0,
        Some(v) => usize::try_from(v.as_u64().ok_or_else(bad_offset)?).map_err(|_| bad_offset())?,
    };
    let total = node.content.chars().count();
    if offset > total || (offset == total && offset > 0) {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "offset_past_end",
        ));
    }
    let mut part: String = node
        .content
        .chars()
        .skip(offset)
        .take(MAX_OPEN_CHARS)
        .collect();
    let next = offset.saturating_add(MAX_OPEN_CHARS);
    if next < total {
        part = format!(
            "{part}\n\n[{} more characters; call {OPEN} with \"offset\": {next}]",
            total - next
        );
    }
    let label = node
        .content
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
mod tests {
    use super::*;
    use bistre_protocol::{ThreadMode, TrustPreset};

    type TestResult = Result<(), Box<dyn std::error::Error>>;

    /// A chat of `turns` question/answer pairs compacted down to its last four messages.
    fn compacted_chat(
        storage: &StorageHandle,
        turns: usize,
    ) -> Result<(String, Vec<NodeRecord>), Box<dyn std::error::Error>> {
        let thread = storage.create_thread(None, "t", ThreadMode::Act, None, None)?;
        let mut parent = None;
        for i in 0..turns {
            let q = storage.append_node(
                thread.id.clone(),
                parent,
                NodeRole::User,
                format!("Question {i} about the Parser{i}"),
                None,
            )?;
            let a = storage.append_node(
                thread.id.clone(),
                Some(q.id),
                NodeRole::Assistant,
                format!("Answer {i}: keep parser{i} strict"),
                None,
            )?;
            parent = Some(a.id);
        }
        let branch = storage.list_nodes(&thread.id)?;
        crate::compaction::create_reversible_compaction(storage, &thread.id, &branch, 4, None)?;
        Ok((thread.id, branch))
    }

    fn run(storage: &StorageHandle, thread: &str, tool: &str, args: &Value) -> BistreResult<Value> {
        let out = dispatch(storage, thread, tool, args)?;
        assert!(out.ok);
        assert_eq!(out.risk_tier, ToolRiskTier::Tier0ReadOnly);
        Ok(serde_json::from_str(&out.output_text).unwrap_or(Value::String(out.output_text)))
    }

    #[test]
    fn a_condensed_message_is_found_and_opened_in_full() -> TestResult {
        let dir = tempfile::tempdir()?;
        let storage = StorageHandle::open(dir.path().join("r.db"))?;
        let (thread, branch) = compacted_chat(&storage, 4)?;

        // Every word must appear, in any case; only condensed messages are searched.
        let found = run(
            &storage,
            &thread,
            SEARCH,
            &json!({ "query": "PARSER1 strict" }),
        )?;
        assert_eq!(
            found.get("matches").and_then(Value::as_array).map(Vec::len),
            Some(1)
        );
        let third = branch.get(3).ok_or("missing branch[3]")?;
        assert_eq!(found.pointer("/matches/0/id"), Some(&json!(third.id)));
        assert_eq!(found.pointer("/matches/0/role"), Some(&json!("assistant")));
        assert_eq!(found.get("more"), Some(&json!(false)));
        let kept = run(&storage, &thread, SEARCH, &json!({ "query": "parser3" }))?;
        assert_eq!(
            kept.get("matches"),
            Some(&json!([])),
            "a message still in the prompt is not repeated"
        );

        let opened = run(&storage, &thread, OPEN, &json!({ "id": third.id }))?;
        assert_eq!(opened, json!(third.content));
        Ok(())
    }

    #[test]
    fn a_long_message_opens_in_parts() -> TestResult {
        let dir = tempfile::tempdir()?;
        let storage = StorageHandle::open(dir.path().join("r.db"))?;
        let thread = storage.create_thread(None, "t", ThreadMode::Act, None, None)?;
        let long = "é".repeat(MAX_OPEN_CHARS + 10);
        let node = storage.append_node(thread.id.clone(), None, NodeRole::Tool, long, None)?;
        let first = dispatch(&storage, &thread.id, OPEN, &json!({ "id": node.id }))?.output_text;
        assert!(first.starts_with(&"é".repeat(MAX_OPEN_CHARS)));
        assert!(first.contains(&format!("\"offset\": {MAX_OPEN_CHARS}")));
        let rest = json!({ "id": node.id, "offset": MAX_OPEN_CHARS });
        let second = dispatch(&storage, &thread.id, OPEN, &rest)?.output_text;
        assert_eq!(second, "é".repeat(10));
        let past = json!({ "id": node.id, "offset": MAX_OPEN_CHARS + 11 });
        assert!(dispatch(&storage, &thread.id, OPEN, &past).is_err());
        Ok(())
    }

    #[test]
    fn matches_are_capped_and_another_chat_stays_closed() -> TestResult {
        let dir = tempfile::tempdir()?;
        let storage = StorageHandle::open(dir.path().join("r.db"))?;
        let (thread, _) = compacted_chat(&storage, MAX_MATCHES + 4)?;
        let found = run(&storage, &thread, SEARCH, &json!({ "query": "question" }))?;
        assert_eq!(
            found.get("matches").and_then(Value::as_array).map(Vec::len),
            Some(MAX_MATCHES)
        );
        assert_eq!(found.get("more"), Some(&json!(true)));

        let (other, other_branch) = compacted_chat(&storage, 4)?;
        assert_ne!(other, thread);
        let foreign = json!({ "id": other_branch.first().ok_or("missing other_branch[0]")?.id });
        assert!(dispatch(&storage, &thread, OPEN, &foreign).is_err());
        assert!(dispatch(&storage, &thread, SEARCH, &json!({ "query": " " })).is_err());
        Ok(())
    }

    #[test]
    fn the_context_start_pin_hides_what_is_before_it() -> TestResult {
        let dir = tempfile::tempdir()?;
        let storage = StorageHandle::open(dir.path().join("r.db"))?;
        let (thread, branch) = compacted_chat(&storage, 4)?;
        let pin_id = branch.get(2).ok_or("missing branch[2]")?.id.clone();
        let first_id = &branch.first().ok_or("missing branch[0]")?.id;
        storage.set_kv_meta(format!("thread_context_start:{thread}"), pin_id)?;
        let found = run(&storage, &thread, SEARCH, &json!({ "query": "parser0" }))?;
        assert_eq!(found.get("matches"), Some(&json!([])));
        assert!(dispatch(&storage, &thread, OPEN, &json!({ "id": first_id })).is_err());
        Ok(())
    }

    #[test]
    fn the_tools_are_offered_only_once_something_is_condensed() -> TestResult {
        let dir = tempfile::tempdir()?;
        let storage = StorageHandle::open(dir.path().join("r.db"))?;
        let (thread, _) = compacted_chat(&storage, 4)?;
        let nodes = storage.list_nodes(&thread)?;
        let projected = crate::compaction::project_effective_history(&nodes, None);
        let names = |cat: &ActiveToolCatalog| -> Vec<String> {
            cat.canonical_schemas
                .iter()
                .filter_map(|s| s.get("name").and_then(Value::as_str).map(str::to_owned))
                .collect()
        };
        let on = || ActiveToolCatalog {
            trust_preset: TrustPreset::GuidedCraft,
            canonical_schemas: vec![json!({ "name": "a" }), json!({ "name": "z" })],
            ..ActiveToolCatalog::default()
        };

        let mut plain = on();
        offer(&mut plain, nodes.get(..2).unwrap_or_default());
        assert_eq!(names(&plain), ["a", "z"]);
        let mut offered = on();
        offer(&mut offered, &projected);
        assert_eq!(names(&offered), ["a", OPEN, SEARCH, "z"]);
        let mut off = ActiveToolCatalog::default();
        offer(&mut off, &projected);
        assert!(off.canonical_schemas.is_empty(), "tools off means none");
        let mut denied = on();
        denied
            .permissions
            .insert(SEARCH.to_owned(), ToolPermission::Off);
        offer(&mut denied, &projected);
        assert_eq!(names(&denied), ["a", OPEN, "z"]);
        assert_eq!(
            crate::tools::classify_tool_risk(SEARCH, &json!({})),
            ToolRiskTier::Tier0ReadOnly
        );
        assert_eq!(
            crate::durability::classify_tool_replay_safety(OPEN),
            crate::durability::ToolReplaySafety::ReplaySafe
        );
        Ok(())
    }
}
