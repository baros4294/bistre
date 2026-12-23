//! Pure portable metadata sanitization and v2 portable JSON thread export formatting.

use crate::export::{
    ThreadExportOptions, filter_export_nodes, filter_portable_meta_json, format_thread_html,
    format_thread_markdown,
};
use crate::{
    BistreError, BistreResult, DiagnosticKey, HtmlExportLocale, NodeRecord, ThreadSummary,
};

/// Volatile/provider-opaque metadata keys stripped during portable export/import (`A-070`, `A-127`).
const VOLATILE_PORTABLE_META_KEYS: [&str; 10] = [
    "server_state",
    "reasoning_blocks",
    "reasoning_details",
    "signature",
    "encrypted_content",
    "thought_signature",
    "redacted_thinking",
    "response_id",
    "interaction_id",
    "provider_response_id",
];

fn scrub_volatile_meta_object(obj: &mut serde_json::Map<String, serde_json::Value>, depth: u8) {
    for volatile in VOLATILE_PORTABLE_META_KEYS {
        obj.remove(volatile);
    }
    if let Some(serde_json::Value::Array(calls)) = obj.get_mut("tool_calls") {
        for call in calls
            .iter_mut()
            .filter_map(serde_json::Value::as_object_mut)
        {
            call.remove("thought_signature");
            call.remove("signature");
            call.remove("encrypted_content");
        }
    }
    if depth < 4
        && let Some(serde_json::Value::Array(segments)) = obj.get_mut("continuation_segments")
    {
        segments.retain_mut(|seg| {
            let Some(seg_obj) = seg.as_object_mut() else {
                return false;
            };
            scrub_volatile_meta_object(seg_obj, depth.saturating_add(1));
            !seg_obj.is_empty()
        });
        if segments.is_empty() {
            obj.remove("continuation_segments");
        }
    }
}

/// Strips volatile/provider-opaque keys (signatures, server response IDs, encrypted blobs) from
/// `provider_meta_json` while preserving portable thinking text, attachments, usage, and safe
/// `continuation_segments` fields (`A-070`, `A-127`).
#[must_use]
pub fn sanitize_portable_meta(raw: Option<&str>) -> Option<String> {
    let text = raw?;
    let Ok(mut val) = serde_json::from_str::<serde_json::Value>(text) else {
        return None;
    };
    if let Some(obj) = val.as_object_mut() {
        scrub_volatile_meta_object(obj, 0);
        if obj.is_empty() {
            return None;
        }
    }
    match serde_json::to_string(&val) {
        Ok(s) => Some(s),
        Err(err) => {
            tracing::debug!(error = %err, "portable metadata serialization failed");
            None
        }
    }
}

/// Formats a single thread and its nodes as the unified v2 portable JSON chat archive (`A-127`)
/// so `export_thread(..., "json")` round-trips cleanly through `import_threads_json`.
pub fn format_exported_thread_json(
    thread: ThreadSummary,
    nodes: Vec<NodeRecord>,
    exported_at_ms: i64,
) -> BistreResult<String> {
    let exported_nodes: Vec<serde_json::Value> = nodes
        .into_iter()
        .map(|node| {
            let mut obj = serde_json::json!({ "id": node.id, "parent_id": node.parent_id, "role": node.role, "content": node.content });
            if let (Some(meta), Some(map)) = (
                sanitize_portable_meta(node.provider_meta_json.as_deref()),
                obj.as_object_mut(),
            ) {
                map.insert("provider_meta_json".into(), meta.into());
            }
            obj
        })
        .collect();
    let mut thread_obj = serde_json::json!({ "title": thread.title, "mode": thread.mode, "topic": thread.topic, "is_pinned": thread.is_pinned, "nodes": exported_nodes });
    if let (Some(head), Some(map)) = (thread.active_head_node_id, thread_obj.as_object_mut()) {
        map.insert("active_head_node_id".into(), head.into());
    }
    let payload = serde_json::json!({ "format_version": 2_u32, "exported_at_ms": exported_at_ms, "threads": [thread_obj] });
    serde_json::to_string_pretty(&payload)
        .map_err(|_| BistreError::new(DiagnosticKey::ExportFailed))
}

/// Dispatches thread export formatting for JSON, HTML, and Markdown with `ThreadExportOptions`.
pub fn format_thread_export(
    thread: ThreadSummary,
    nodes: Vec<NodeRecord>,
    format: &str,
    options: ThreadExportOptions,
    locale: Option<&HtmlExportLocale>,
    exported_at_ms: i64,
) -> BistreResult<String> {
    if format.eq_ignore_ascii_case("json") {
        let filtered = filter_export_nodes(nodes, options)
            .into_iter()
            .map(|mut node| {
                if !options.include_thinking || !options.include_tools {
                    let clean = sanitize_portable_meta(node.provider_meta_json.as_deref());
                    node.provider_meta_json = filter_portable_meta_json(clean, options);
                }
                node
            })
            .collect();
        return format_exported_thread_json(thread, filtered, exported_at_ms);
    }
    if format.eq_ignore_ascii_case("html") {
        let fallback = HtmlExportLocale::from_locale("en");
        let resolved = locale.unwrap_or(&fallback);
        return Ok(format_thread_html(
            &thread,
            nodes,
            options,
            resolved,
            sanitize_portable_meta,
        ));
    }
    Ok(format_thread_markdown(
        &thread,
        nodes,
        options,
        sanitize_portable_meta,
    ))
}
