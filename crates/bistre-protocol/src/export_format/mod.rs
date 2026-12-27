//! Pure portable metadata sanitization and v2 portable JSON thread export formatting.

use serde::Serialize;

use crate::export::{
    ThreadExportOptions, filter_export_nodes, filter_portable_meta_json, format_thread_html,
    format_thread_markdown,
};
use crate::{
    BistreError, BistreResult, DiagnosticKey, HtmlExportLocale, NodeRecord, NodeRole, ThreadMode,
    ThreadSummary,
};

/// Volatile/provider-opaque metadata keys stripped during portable export/import.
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
/// `continuation_segments` fields.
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

#[derive(Serialize)]
struct ExportedArchive {
    format_version: u32,
    exported_at_ms: i64,
    threads: [ExportedThread; 1],
}

#[derive(Serialize)]
struct ExportedThread {
    title: String,
    mode: ThreadMode,
    topic: String,
    is_pinned: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    active_head_node_id: Option<String>,
    nodes: Vec<ExportedNode>,
}

#[derive(Serialize)]
struct ExportedNode {
    id: String,
    parent_id: Option<String>,
    role: NodeRole,
    content: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    provider_meta_json: Option<String>,
}

/// Formats a single thread and its nodes as the unified v2 portable JSON chat archive
/// so `export_thread(..., "json")` round-trips cleanly through `import_threads_json`.
pub fn format_exported_thread_json(
    thread: ThreadSummary,
    nodes: Vec<NodeRecord>,
    exported_at_ms: i64,
) -> BistreResult<String> {
    let exported_nodes: Vec<ExportedNode> = nodes
        .into_iter()
        .map(|node| ExportedNode {
            id: node.id,
            parent_id: node.parent_id,
            role: node.role,
            content: node.content,
            provider_meta_json: sanitize_portable_meta(node.provider_meta_json.as_deref()),
        })
        .collect();
    let payload = ExportedArchive {
        format_version: 2,
        exported_at_ms,
        threads: [ExportedThread {
            title: thread.title,
            mode: thread.mode,
            topic: thread.topic,
            is_pinned: thread.is_pinned,
            active_head_node_id: thread.active_head_node_id,
            nodes: exported_nodes,
        }],
    };
    let compact =
        serde_json::to_vec(&payload).map_err(|_| BistreError::new(DiagnosticKey::ExportFailed))?;
    Ok(crate::indent_compact_json(&compact))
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

#[cfg(test)]
mod tests {
    use super::format_exported_thread_json;
    use crate::{NodeRecord, NodeRole, ThreadMode, ThreadSummary};

    type TestResult = Result<(), Box<dyn std::error::Error>>;

    fn make_thread(head: Option<&str>) -> ThreadSummary {
        ThreadSummary {
            id: "t1".to_owned(),
            workspace_id: String::new(),
            title: "Portable Archive".to_owned(),
            mode: ThreadMode::Act,
            topic: "rust".to_owned(),
            assistant_id: String::new(),
            is_pinned: true,
            active_head_node_id: head.map(str::to_owned),
            provider_id_override: None,
            model_id_override: None,
            system_prompt_override: None,
            temperature_milli: None,
            max_output_tokens: None,
            top_p_milli: None,
            created_at_ms: 100,
            updated_at_ms: 200,
        }
    }

    #[test]
    fn v2_json_archive_round_trip_and_optional_field_omission() -> TestResult {
        let nodes = vec![
            NodeRecord {
                id: "n1".to_owned(),
                thread_id: "t1".to_owned(),
                parent_id: None,
                role: NodeRole::User,
                content: "Hello".to_owned(),
                provider_meta_json: Some(r#"{"response_id":"volatile-only"}"#.to_owned()),
                created_at_ms: 101,
            },
            NodeRecord {
                id: "n2".to_owned(),
                thread_id: "t1".to_owned(),
                parent_id: Some("n1".to_owned()),
                role: NodeRole::Assistant,
                content: "Hi".to_owned(),
                provider_meta_json: Some(
                    r#"{"model_id":"test-chat-model","signature":"drop-me"}"#.to_owned(),
                ),
                created_at_ms: 102,
            },
        ];
        let raw = format_exported_thread_json(make_thread(Some("n2")), nodes, 999)?;
        let parsed: serde_json::Value = serde_json::from_str(&raw)?;
        assert_eq!(
            parsed.pointer("/format_version"),
            Some(&serde_json::json!(2))
        );
        assert_eq!(
            parsed.pointer("/exported_at_ms"),
            Some(&serde_json::json!(999))
        );
        let thread = parsed
            .pointer("/threads/0")
            .ok_or("missing exported thread")?;
        assert_eq!(
            thread.get("title"),
            Some(&serde_json::json!("Portable Archive"))
        );
        assert_eq!(
            thread.get("active_head_node_id"),
            Some(&serde_json::json!("n2"))
        );
        let first_node = thread.pointer("/nodes/0").ok_or("missing first node")?;
        assert!(
            first_node
                .get("parent_id")
                .is_some_and(serde_json::Value::is_null)
        );
        assert!(first_node.get("provider_meta_json").is_none());
        let meta = thread
            .pointer("/nodes/1/provider_meta_json")
            .and_then(serde_json::Value::as_str)
            .ok_or("missing sanitized provider_meta_json")?;
        assert!(meta.contains("test-chat-model"));
        assert!(!meta.contains("signature"));

        let no_head = format_exported_thread_json(make_thread(None), Vec::new(), 1000)?;
        let parsed_no_head: serde_json::Value = serde_json::from_str(&no_head)?;
        let thread_no_head = parsed_no_head
            .pointer("/threads/0")
            .ok_or("missing thread")?;
        assert!(thread_no_head.get("active_head_node_id").is_none());
        Ok(())
    }
}
