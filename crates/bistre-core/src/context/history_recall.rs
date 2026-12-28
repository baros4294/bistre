//! Lossless recall after compaction: a summary stands in for earlier messages in the prompt,
//! but every message stays saved. Two read-only tools let the model search the condensed
//! messages (`history_search`) and open any saved message of the branch in full
//! (`history_open`), so nothing a summary left out is lost (Spec 04, ADR-0005).

use std::sync::LazyLock;

use bistre_protocol::{
    BistreError, BistreResult, DagBranchRelation, DiagnosticKey, HybridSourceKind, NodeRecord,
    NodeRole, TrustPreset, classify_tool_outcome, scan_lexical_relevance, score_hybrid_candidate,
};
use bistre_storage::{HybridSearchQuery, StorageHandle};
use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::{
    agent_tools::{ActiveToolCatalog, ToolPermission, WireFunctionDef},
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
        crate::context::parsed_history::json_has_true_bool_flag(raw, "branch_fold")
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
                .any(|s| s.name.as_ref() == name)
        {
            continue;
        }
        catalog.canonical_schemas.push(schema);
    }
}

static HISTORY_SEARCH_SCHEMA: LazyLock<WireFunctionDef> = LazyLock::new(|| {
    let desc = format!(
        "Search earlier messages of this chat and scoped saved memory notes via unified hybrid ranking. Defaults strictly to this chat and its scoped memory; set cross_thread=true to recall non-private chats in the same workspace, or include_memories=false to exclude memory notes. Returns up to {MAX_MATCHES} ranked matches with message ids for {OPEN}."
    );
    crate::tools::parse_tool_def(
        SEARCH,
        &desc,
        r#"{"type":"object","properties":{"query":{"type":"string","description":"Words to find."},"cross_thread":{"type":"boolean","description":"Optional explicit opt-in to search other non-private chats in the same workspace (default false)."},"include_memories":{"type":"boolean","description":"Include scoped persistent memory notes in hybrid results (default true)."}},"required":["query"]}"#,
    )
});

static HISTORY_OPEN_SCHEMA: LazyLock<WireFunctionDef> = LazyLock::new(|| {
    let desc = format!(
        "Open one saved message of this chat in full by its id (from {SEARCH}). Long messages come in parts of {MAX_OPEN_CHARS} characters; pass the offset the last part names to read on."
    );
    crate::tools::parse_tool_def(
        OPEN,
        &desc,
        r#"{"type":"object","properties":{"id":{"type":"string"},"offset":{"type":"integer","minimum":0}},"required":["id"]}"#,
    )
});

fn search_schema() -> WireFunctionDef {
    HISTORY_SEARCH_SCHEMA.clone()
}

fn open_schema() -> WireFunctionDef {
    HISTORY_OPEN_SCHEMA.clone()
}

/// Runs `history_search` or `history_open` on the chat's active branch.
pub(crate) fn dispatch(
    storage: &StorageHandle,
    thread_id: &str,
    tool_name: &str,
    args: &Value,
) -> BistreResult<ToolExecutionOutput> {
    let (branch, pin, workspace_id, excluded) = active_branch(storage, thread_id)?;
    let (summary, output_text) = match tool_name {
        SEARCH => search(
            storage,
            thread_id,
            &workspace_id,
            &branch,
            pin.as_deref(),
            &excluded,
            args,
        )?,
        OPEN => open(&branch, pin.as_deref(), args)?,
        _ => {
            return Err(crate::tool_spill::err_invalid("unknown_tool"));
        }
    };
    Ok(ToolExecutionOutput::readonly(tool_name, summary, output_text).already_framed())
}

type ActiveBranchContext = (
    Vec<NodeRecord>,
    Option<String>,
    String,
    std::collections::HashSet<String>,
);

/// The branch ending at the chat's active head (a run's tool results extend it), filtered for
/// user-excluded messages (fail closed), the context-start pin, and the thread workspace ID.
fn active_branch(storage: &StorageHandle, thread_id: &str) -> BistreResult<ActiveBranchContext> {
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
    Ok((branch, pin, workspace_id, excluded.into_iter().collect()))
}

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

#[derive(Deserialize)]
struct HistorySearchArgs<'a> {
    #[serde(default)]
    query: Option<&'a str>,
    #[serde(default)]
    cross_thread: Option<bool>,
    #[serde(default)]
    include_memories: Option<bool>,
}

enum RawOffset {
    Valid(u64),
    Invalid,
}

impl<'de> Deserialize<'de> for RawOffset {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct RawOffsetVisitor;

        impl<'de> serde::de::Visitor<'de> for RawOffsetVisitor {
            type Value = RawOffset;

            fn expecting(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
                f.write_str("a JSON offset value")
            }

            fn visit_u64<E: serde::de::Error>(self, v: u64) -> Result<Self::Value, E> {
                Ok(RawOffset::Valid(v))
            }

            fn visit_i64<E: serde::de::Error>(self, v: i64) -> Result<Self::Value, E> {
                Ok(u64::try_from(v).map_or(RawOffset::Invalid, RawOffset::Valid))
            }

            fn visit_u128<E: serde::de::Error>(self, v: u128) -> Result<Self::Value, E> {
                Ok(u64::try_from(v).map_or(RawOffset::Invalid, RawOffset::Valid))
            }

            fn visit_bool<E: serde::de::Error>(self, _: bool) -> Result<Self::Value, E> {
                Ok(RawOffset::Invalid)
            }

            fn visit_f64<E: serde::de::Error>(self, _: f64) -> Result<Self::Value, E> {
                Ok(RawOffset::Invalid)
            }

            fn visit_str<E: serde::de::Error>(self, _: &str) -> Result<Self::Value, E> {
                Ok(RawOffset::Invalid)
            }

            fn visit_bytes<E: serde::de::Error>(self, _: &[u8]) -> Result<Self::Value, E> {
                Ok(RawOffset::Invalid)
            }

            fn visit_unit<E: serde::de::Error>(self) -> Result<Self::Value, E> {
                Ok(RawOffset::Invalid)
            }

            fn visit_none<E: serde::de::Error>(self) -> Result<Self::Value, E> {
                Ok(RawOffset::Invalid)
            }

            fn visit_some<D: serde::Deserializer<'de>>(
                self,
                deserializer: D,
            ) -> Result<Self::Value, D::Error> {
                deserializer.deserialize_any(self)
            }

            fn visit_newtype_struct<D: serde::Deserializer<'de>>(
                self,
                deserializer: D,
            ) -> Result<Self::Value, D::Error> {
                deserializer.deserialize_any(self)
            }

            fn visit_seq<A: serde::de::SeqAccess<'de>>(
                self,
                mut seq: A,
            ) -> Result<Self::Value, A::Error> {
                while seq.next_element::<serde::de::IgnoredAny>()?.is_some() {}
                Ok(RawOffset::Invalid)
            }

            fn visit_map<A: serde::de::MapAccess<'de>>(
                self,
                mut map: A,
            ) -> Result<Self::Value, A::Error> {
                while map
                    .next_entry::<serde::de::IgnoredAny, serde::de::IgnoredAny>()?
                    .is_some()
                {}
                Ok(RawOffset::Invalid)
            }
        }

        deserializer.deserialize_any(RawOffsetVisitor)
    }
}

#[derive(Deserialize)]
struct HistoryOpenArgs<'a> {
    id: &'a str,
    #[serde(default)]
    offset: Option<RawOffset>,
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

fn unwrap_tool_content(node: &NodeRecord) -> (Option<String>, String) {
    if node.role != NodeRole::Tool {
        return (None, node.content.clone());
    }
    match crate::tools::untrusted::unwrap_untrusted_envelopes(&node.content, "history_tool") {
        Some((src, plain)) => (Some(src), plain),
        None => (Some("history_tool".to_owned()), node.content.clone()),
    }
}

#[derive(serde::Deserialize)]
struct ToolResultNameMeta<'a> {
    #[serde(default, borrow)]
    tool_result: Option<ToolResultNameOnly<'a>>,
}

#[derive(serde::Deserialize)]
struct ToolResultNameOnly<'a> {
    #[serde(default, borrow)]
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

type RankedMatch = (f64, i64, String, HistoryMatchRow);

fn format_external_hit_text(role: Option<NodeRole>, snippet: &str) -> String {
    if role == Some(NodeRole::Tool) {
        crate::tools::untrusted::rewrap_untrusted_snippet(snippet, "history_tool")
    } else {
        snippet.to_owned()
    }
}

fn push_hybrid_hit(
    hit: bistre_protocol::HybridSearchHit,
    hq: &HybridSearchQuery<'_>,
    by_id: &std::collections::HashMap<&str, &NodeRecord>,
    excluded: &std::collections::HashSet<String>,
    words: &[String],
    seen: &mut std::collections::HashSet<String>,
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
    excluded: &std::collections::HashSet<String>,
    words: &[String],
) -> Vec<RankedMatch> {
    let query_lower = hq.query.trim().to_lowercase();
    let by_id: std::collections::HashMap<&str, &NodeRecord> =
        condensed.iter().map(|n| (n.id.as_str(), n)).collect();
    let mut ranked: Vec<RankedMatch> = Vec::new();
    let mut seen = std::collections::HashSet::new();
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

fn search(
    storage: &StorageHandle,
    thread_id: &str,
    workspace_id: &str,
    branch: &[NodeRecord],
    pin: Option<&str>,
    excluded: &std::collections::HashSet<String>,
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
    let project_id = crate::agent_context::resolve_thread_project(storage, thread_id);
    let mut hq = HybridSearchQuery::new(query.trim(), thread_id);
    hq.workspace_id = Some(workspace_id);
    hq.project_id = project_id.as_deref();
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

fn open(branch: &[NodeRecord], pin: Option<&str>, args: &Value) -> BistreResult<(String, String)> {
    let parsed = HistoryOpenArgs::deserialize(args)
        .map_err(|_| BistreError::new(DiagnosticKey::InvalidInput))?;
    let start = pin
        .and_then(|p| branch.iter().position(|n| n.id == p))
        .unwrap_or(0);
    let node = branch
        .get(start..)
        .unwrap_or_default()
        .iter()
        .find(|n| n.id == parsed.id)
        .ok_or_else(|| crate::tool_spill::err_not_found("not_in_chat"))?;
    let bad_offset = || crate::tool_spill::err_invalid("bad_offset");
    let offset = match parsed.offset {
        None => 0,
        Some(RawOffset::Valid(v)) => usize::try_from(v).map_err(|_| bad_offset())?,
        Some(RawOffset::Invalid) => return Err(bad_offset()),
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
