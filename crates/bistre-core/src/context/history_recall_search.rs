//! Hybrid search ranking and snippet formatting for `history_recall`.

use bistre_protocol::ThinDeserialize;
use std::collections::{HashMap, HashSet};

use bistre_protocol::{
    BistreResult, DagBranchRelation, HybridSearchHit, HybridSourceKind, NodeRecord, NodeRole,
    classify_tool_outcome, scan_lexical_relevance, score_hybrid_candidate,
};
use bistre_storage::{HybridSearchQuery, StorageHandle};
use serde::{Deserialize, Serialize};
use serde_json::Value;

use super::history_recall::{MAX_MATCHES, MAX_QUERY_CHARS, MAX_STEP_LABEL_CHARS, SNIPPET_CHARS};

#[derive(Default, Serialize)]
struct HistoryMatchRow {
    id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    thread_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    kind: Option<&'static str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    scope: Option<&'static str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    key: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    role: Option<&'static str>,
    text: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    summary_id: Option<String>,
}

#[derive(Serialize)]
struct HistorySearchResponse {
    matches: Vec<HistoryMatchRow>,
    more: bool,
}

#[derive(ThinDeserialize)]
struct HistorySearchArgs<'a> {
    #[thin_serde(default)]
    query: Option<&'a str>,
    #[thin_serde(default)]
    cross_thread: Option<bool>,
    #[thin_serde(default)]
    include_memories: Option<bool>,
}

fn match_row(node: &NodeRecord, text: String, summary_id: Option<String>) -> HistoryMatchRow {
    HistoryMatchRow {
        id: node.id.clone(),
        role: Some(node.role.as_str()),
        text,
        summary_id,
        ..HistoryMatchRow::default()
    }
}

pub(super) fn unwrap_tool_content(node: &NodeRecord) -> (Option<String>, String) {
    if node.role != NodeRole::Tool {
        return (None, node.content.clone());
    }
    match crate::tools::untrusted::unwrap_untrusted_envelopes(&node.content, "history_tool") {
        Some((src, plain)) => (Some(src), plain),
        None => (Some("history_tool".to_owned()), node.content.clone()),
    }
}

#[derive(ThinDeserialize)]
struct ToolResultNameMeta<'a> {
    #[thin_serde(default, borrow)]
    tool_result: Option<ToolResultNameOnly<'a>>,
}

#[derive(ThinDeserialize)]
struct ToolResultNameOnly<'a> {
    #[thin_serde(default, borrow)]
    name: Option<std::borrow::Cow<'a, str>>,
}

fn bounded_searchable_text(node: &NodeRecord) -> (Option<String>, String) {
    let (source, plain) = unwrap_tool_content(node);
    // Index/recall strictly bounded tool names, file paths, and summaries; never raw write/edit bodies.
    if node.role == NodeRole::Tool
        && let Some(raw) = node.provider_meta_json.as_deref()
        && (raw.contains("tool_result") || raw.contains('\\'))
        && let Some(meta) =
            crate::events::ok_or_log(serde_json::from_str::<ToolResultNameMeta<'_>>(raw), |err| {
                tracing::trace!(error = %err, "ignoring malformed tool_result metadata");
            })
        && let Some(name) = meta.tool_result.and_then(|tr| tr.name)
        && matches!(name.as_ref(), "write" | "edit")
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

pub(super) fn format_recalled_snippet(source: Option<&str>, snip: &str) -> String {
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

type RankedMatch = (f64, i64, String, HistoryMatchRow);

fn format_external_hit_text(role: Option<NodeRole>, snippet: &str) -> String {
    if role == Some(NodeRole::Tool) {
        crate::tools::untrusted::rewrap_untrusted_snippet(snippet, "history_tool")
    } else {
        snippet.to_owned()
    }
}

fn push_hybrid_hit(
    hit: HybridSearchHit,
    hq: &HybridSearchQuery<'_>,
    by_id: &HashMap<&str, &NodeRecord>,
    excluded: &HashSet<String>,
    words: &[String],
    seen: &mut HashSet<String>,
    ranked: &mut Vec<RankedMatch>,
) {
    if hit.source_kind == HybridSourceKind::MemoryEntry {
        if seen.insert(format!("mem:{}", hit.id)) {
            let framed = crate::tools::untrusted::wrap_untrusted("saved_memory", &hit.snippet);
            let row = HistoryMatchRow {
                id: hit.id.clone(),
                kind: Some("memory"),
                scope: Some(hit.memory_scope.map_or("global", |s| s.as_str())),
                key: Some(hit.memory_key.unwrap_or_default()),
                text: framed,
                ..HistoryMatchRow::default()
            };
            ranked.push((hit.score.total, hit.created_at_ms, hit.id, row));
        }
        return;
    }
    if hit.thread_id == hq.thread_id && excluded.contains(&hit.id) {
        return;
    }
    if let Some(&node) = by_id.get(hit.id.as_str()) {
        let (source, text) = bounded_searchable_text(node);
        let lower = text.to_lowercase();
        if words.iter().any(|w| lower.contains(w.as_str())) && seen.insert(node.id.clone()) {
            let plain_snip = if node.role == NodeRole::Tool {
                snippet(&text, first_match_char_index(&lower, words))
            } else if text.len() == node.content.len() {
                hit.snippet
            } else {
                text
            };
            let framed = format_recalled_snippet(source.as_deref(), &plain_snip);
            ranked.push((
                hit.score.total,
                node.created_at_ms,
                node.id.clone(),
                match_row(node, framed, None),
            ));
        }
    } else if hit.thread_id == hq.thread_id
        && hit.branch_relation == DagBranchRelation::SiblingBranch
        && seen.insert(hit.id.clone())
    {
        let text = format_external_hit_text(hit.role, &hit.snippet);
        let row = HistoryMatchRow {
            id: hit.id.clone(),
            role: Some(hit.role.map_or("assistant", NodeRole::as_str)),
            text,
            ..HistoryMatchRow::default()
        };
        ranked.push((hit.score.total, hit.created_at_ms, hit.id, row));
    } else if hq.allow_cross_thread && hit.thread_id != hq.thread_id && seen.insert(hit.id.clone())
    {
        let text = format_external_hit_text(hit.role, &hit.snippet);
        let row = HistoryMatchRow {
            id: hit.id.clone(),
            thread_id: Some(hit.thread_id),
            role: Some(hit.role.map_or("assistant", NodeRole::as_str)),
            text,
            ..HistoryMatchRow::default()
        };
        ranked.push((hit.score.total, hit.created_at_ms, hit.id, row));
    }
}

fn collect_ranked_matches(
    storage: &StorageHandle,
    hq: &HybridSearchQuery<'_>,
    condensed: &[NodeRecord],
    pin: Option<&str>,
    excluded: &HashSet<String>,
    words: &[String],
) -> Vec<RankedMatch> {
    let query_lower = hq.query.trim().to_lowercase();
    let by_id: HashMap<&str, &NodeRecord> = condensed.iter().map(|n| (n.id.as_str(), n)).collect();
    let mut ranked: Vec<RankedMatch> = Vec::new();
    let mut seen = HashSet::new();
    match storage.hybrid_search(hq) {
        Ok(hits) => {
            for hit in hits {
                push_hybrid_hit(hit, hq, &by_id, excluded, words, &mut seen, &mut ranked);
            }
        }
        Err(err) => crate::events::warn_err(
            &err,
            "history_search hybrid lookup failed; scanning active branch",
        ),
    }
    let ref_ms = condensed.iter().map(|n| n.created_at_ms).max().unwrap_or(0);
    for node in condensed {
        if seen.contains(node.id.as_str()) {
            continue;
        }
        let (source, text) = bounded_searchable_text(node);
        let lower = text.to_lowercase();
        if !words.iter().all(|w| lower.contains(w.as_str())) {
            continue;
        }
        let plain_snip = snippet(&text, first_match_char_index(&lower, words));
        let rel = scan_lexical_relevance(&plain_snip, &query_lower, words);
        let outcome = classify_tool_outcome(
            node.role,
            node.provider_meta_json.as_deref(),
            None,
            &node.content,
            false,
        );
        let is_pinned = pin.is_some_and(|p| p == node.id.as_str());
        let score = score_hybrid_candidate(
            rel,
            DagBranchRelation::ActiveBranchAncestor,
            outcome,
            is_pinned,
            node.created_at_ms,
            ref_ms,
        );
        let framed = format_recalled_snippet(source.as_deref(), &plain_snip);
        ranked.push((
            score.total,
            node.created_at_ms,
            node.id.clone(),
            match_row(node, framed, None),
        ));
    }
    bistre_protocol::sort_by_thin(&mut ranked, &mut |a, b| {
        b.0.total_cmp(&a.0)
            .then_with(|| b.1.cmp(&a.1))
            .then_with(|| a.2.cmp(&b.2))
    });
    ranked
}

pub(super) fn search(
    storage: &StorageHandle,
    thread_id: &str,
    workspace_id: &str,
    branch: &[NodeRecord],
    pin: Option<&str>,
    excluded: &HashSet<String>,
    args: &Value,
) -> BistreResult<(String, String)> {
    let parsed = HistorySearchArgs::deserialize(args)
        .map_err(|_| crate::tool_spill::err_invalid("empty_query"))?;
    let query: String = parsed
        .query
        .unwrap_or_default()
        .chars()
        .take(MAX_QUERY_CHARS)
        .collect();
    let allow_cross_thread = parsed.cross_thread.unwrap_or(false);
    let include_memories = parsed.include_memories.unwrap_or(true);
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
    let mut hq = HybridSearchQuery::new(query.trim(), thread_id);
    hq.workspace_id = Some(workspace_id);
    hq.allow_cross_thread = allow_cross_thread;
    hq.include_memories = include_memories;
    hq.limit = u32::try_from(MAX_MATCHES * 4).unwrap_or(80);
    let ranked = collect_ranked_matches(storage, &hq, condensed, pin, excluded, &words);
    let more = ranked.len() > MAX_MATCHES;
    let matches: Vec<HistoryMatchRow> = ranked
        .into_iter()
        .take(MAX_MATCHES)
        .map(|(_, _, _, row)| row)
        .collect();
    let label = query.trim().chars().take(MAX_STEP_LABEL_CHARS).collect();
    let output = serde_json::to_string(&HistorySearchResponse { matches, more })
        .map_err(|_| crate::tool_spill::err_internal("history_search_encode"))?;
    Ok((label, output))
}

/// About [`SNIPPET_CHARS`] characters around character `at`, whitespace folded.
fn snippet(text: &str, at: usize) -> String {
    let start = at.saturating_sub(SNIPPET_CHARS / 3);
    let piece: String = text.chars().skip(start).take(SNIPPET_CHARS).collect();
    piece.split_whitespace().collect::<Vec<_>>().join(" ")
}
