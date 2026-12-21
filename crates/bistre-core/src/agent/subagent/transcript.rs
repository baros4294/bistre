//! Two-stage bounded transcript forensics (`index` and `slice`) over `subagent_transcript_nodes`.

use bistre_protocol::{
    BistreResult, NodeRole, SubagentInspectMode, SubagentTranscriptEntry,
    SubagentTranscriptIndexRow, SubagentTranscriptSlice,
};
use bistre_storage::{StorageHandle, SubagentTranscriptNode};
use serde_json::Value;

const DEFAULT_SLICE_MAX_CHARS: usize = 2_000;
const MAX_SLICE_PAGE_ITEMS: usize = 50;

/// Two-stage bounded forensics over `subagent_transcript_nodes`.
pub(crate) fn list_subagent_transcript(
    storage: &StorageHandle,
    sub_run_id: &str,
    cursor: Option<u32>,
    mode: SubagentInspectMode,
    step_range: Option<(u32, u32)>,
    max_chars: Option<u32>,
) -> BistreResult<SubagentTranscriptSlice> {
    let all = storage.list_subagent_transcript_nodes(sub_run_id)?;
    let total = u32::try_from(all.len()).unwrap_or(u32::MAX);
    let start = cursor.map_or(0, |c| usize::try_from(c).unwrap_or(0));
    let char_cap = max_chars
        .map_or(DEFAULT_SLICE_MAX_CHARS, |m| {
            usize::try_from(m).unwrap_or(DEFAULT_SLICE_MAX_CHARS)
        })
        .clamp(100, 16_000);

    let filtered: Vec<(u32, &SubagentTranscriptNode)> = all
        .iter()
        .enumerate()
        .map(|(idx, node)| (u32::try_from(idx).unwrap_or(u32::MAX), node))
        .filter(|(step, _)| step_range.is_none_or(|(lo, hi)| *step >= lo && *step <= hi))
        .skip(start)
        .take(MAX_SLICE_PAGE_ITEMS)
        .collect();

    let next_cursor = if start.saturating_add(filtered.len()) < all.len() {
        match u32::try_from(start.saturating_add(filtered.len())) {
            Ok(cursor) => Some(cursor),
            Err(_) => None,
        }
    } else {
        None
    };

    match mode {
        SubagentInspectMode::Index => {
            let index_rows = filtered
                .into_iter()
                .map(|(step, node)| build_index_row(step, node))
                .collect();
            Ok(SubagentTranscriptSlice {
                sub_run_id: sub_run_id.to_owned(),
                mode,
                total_entries: total,
                next_cursor,
                index_rows,
                entries: Vec::new(),
            })
        }
        SubagentInspectMode::Slice => {
            let entries = filtered
                .into_iter()
                .map(|(step, node)| build_slice_entry(step, node, char_cap))
                .collect();
            Ok(SubagentTranscriptSlice {
                sub_run_id: sub_run_id.to_owned(),
                mode,
                total_entries: total,
                next_cursor,
                index_rows: Vec::new(),
                entries,
            })
        }
    }
}

fn extract_meta_fields(meta_json: Option<&str>) -> (Option<String>, String, bool) {
    let Some(raw) = meta_json else {
        return (None, "ok".to_owned(), false);
    };
    let Ok(val) = serde_json::from_str::<Value>(raw) else {
        return (None, "ok".to_owned(), false);
    };
    if let Some(tr) = val.get("tool_result") {
        let name = tr.get("name").and_then(Value::as_str).map(str::to_owned);
        let err = tr.get("is_error").and_then(Value::as_bool).unwrap_or(false);
        let status = tr
            .get("status")
            .and_then(Value::as_str)
            .unwrap_or(if err { "error" } else { "ok" })
            .to_owned();
        return (name, status, err);
    }
    if let Some(calls) = val.get("tool_calls").and_then(Value::as_array) {
        let first = calls
            .first()
            .and_then(|c| c.get("name"))
            .and_then(Value::as_str)
            .map(str::to_owned);
        return (first, "tool_use".to_owned(), false);
    }
    (None, "ok".to_owned(), false)
}

fn build_index_row(step: u32, node: &SubagentTranscriptNode) -> SubagentTranscriptIndexRow {
    let (tool_name, status, error_flag) = extract_meta_fields(node.provider_meta_json.as_deref());
    let event_type = match node.role {
        NodeRole::Tool => "tool_result",
        NodeRole::Assistant if tool_name.is_some() => "tool_call",
        NodeRole::Assistant => "assistant",
        NodeRole::User => "user",
        NodeRole::System => "system",
        NodeRole::CompactionSummary => "compaction_summary",
    }
    .to_owned();
    SubagentTranscriptIndexRow {
        step,
        event_type,
        tool_name,
        status,
        char_len: u32::try_from(node.content.chars().count()).unwrap_or(u32::MAX),
        error_flag,
    }
}

fn build_slice_entry(
    step: u32,
    node: &SubagentTranscriptNode,
    char_cap: usize,
) -> SubagentTranscriptEntry {
    let (tool_name, status, _) = extract_meta_fields(node.provider_meta_json.as_deref());
    let total_chars = node.content.chars().count();
    let truncated = total_chars > char_cap;
    let content = if truncated {
        let mut s: String = node.content.chars().take(char_cap).collect();
        s.push_str("...[truncated]");
        s
    } else {
        node.content.clone()
    };
    SubagentTranscriptEntry {
        id: node.id.clone(),
        step,
        role: node.role,
        content,
        tool_name,
        status,
        created_at_ms: node.created_at_ms,
        truncated,
    }
}
