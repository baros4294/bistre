//! Pure portable metadata sanitization and v2 portable JSON thread export formatting.

use std::borrow::Cow;
use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};
use serde_json::value::RawValue;

use crate::export::{
    ThreadExportOptions, filter_export_nodes, format_thread_html, format_thread_markdown,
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

#[derive(Deserialize, Serialize, PartialEq, Eq, PartialOrd, Ord)]
#[serde(transparent)]
struct BorrowedKey<'a>(#[serde(borrow)] Cow<'a, str>);

enum ScrubbedValue<'a> {
    Raw(&'a RawValue),
    Object(BTreeMap<BorrowedKey<'a>, ScrubbedValue<'a>>),
    Array(Vec<ScrubbedValue<'a>>),
}

impl Serialize for ScrubbedValue<'_> {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        match self {
            Self::Raw(raw) => raw.serialize(serializer),
            Self::Object(map) => map.serialize(serializer),
            Self::Array(items) => items.serialize(serializer),
        }
    }
}

#[derive(Clone, Copy)]
struct MetaScrubFlags {
    strip_volatile: bool,
    include_thinking: bool,
    include_tools: bool,
}

fn scrub_tool_calls_array<'a>(raw: &'a RawValue) -> ScrubbedValue<'a> {
    let s = raw.get().trim();
    if !s.starts_with('[') {
        return ScrubbedValue::Raw(raw);
    }
    let Ok(items) = serde_json::from_str::<Vec<&'a RawValue>>(s) else {
        return ScrubbedValue::Raw(raw);
    };
    let mut out = Vec::with_capacity(items.len());
    for item in items {
        let item_s = item.get().trim();
        if item_s.starts_with('{')
            && let Ok(call_map) =
                serde_json::from_str::<BTreeMap<BorrowedKey<'a>, &'a RawValue>>(item_s)
        {
            let mut cleaned = BTreeMap::new();
            for (k, v) in call_map {
                if !matches!(
                    k.0.as_ref(),
                    "thought_signature" | "signature" | "encrypted_content"
                ) {
                    cleaned.insert(k, ScrubbedValue::Raw(v));
                }
            }
            out.push(ScrubbedValue::Object(cleaned));
        } else {
            out.push(ScrubbedValue::Raw(item));
        }
    }
    ScrubbedValue::Array(out)
}

fn scrub_meta_object<'a>(
    raw: &'a RawValue,
    flags: MetaScrubFlags,
    depth: u8,
) -> Option<BTreeMap<BorrowedKey<'a>, ScrubbedValue<'a>>> {
    let Ok(map) = serde_json::from_str::<BTreeMap<BorrowedKey<'a>, &'a RawValue>>(raw.get().trim())
    else {
        return None;
    };
    let mut out = BTreeMap::new();
    for (k, v) in map {
        let key = k.0.as_ref();
        if flags.strip_volatile && VOLATILE_PORTABLE_META_KEYS.contains(&key) {
            continue;
        }
        if !flags.include_thinking && key == "thinking_text" {
            continue;
        }
        if !flags.include_tools && key == "tool_calls" {
            continue;
        }
        if key == "tool_calls" && flags.strip_volatile {
            out.insert(k, scrub_tool_calls_array(v));
            continue;
        }
        if key == "continuation_segments"
            && depth < 4
            && v.get().trim().starts_with('[')
            && let Ok(segments) = serde_json::from_str::<Vec<&'a RawValue>>(v.get().trim())
        {
            let kept: Vec<ScrubbedValue<'a>> = segments
                .into_iter()
                .filter_map(|seg| {
                    seg.get()
                        .trim()
                        .starts_with('{')
                        .then(|| scrub_meta_object(seg, flags, depth.saturating_add(1)))
                        .flatten()
                        .map(ScrubbedValue::Object)
                })
                .collect();
            if !kept.is_empty() {
                out.insert(k, ScrubbedValue::Array(kept));
            }
            continue;
        }
        out.insert(k, ScrubbedValue::Raw(v));
    }
    (!out.is_empty()).then_some(out)
}

pub(crate) fn scrub_portable_meta_json(
    raw: Option<&str>,
    strip_volatile: bool,
    options: ThreadExportOptions,
) -> Option<String> {
    let text = raw?;
    let Ok(root) = serde_json::from_str::<&RawValue>(text) else {
        return None;
    };
    let flags = MetaScrubFlags {
        strip_volatile,
        include_thinking: options.include_thinking,
        include_tools: options.include_tools,
    };
    let scrubbed = if root.get().trim().starts_with('{') {
        ScrubbedValue::Object(scrub_meta_object(root, flags, 0)?)
    } else {
        ScrubbedValue::Raw(root)
    };
    match serde_json::to_string(&scrubbed) {
        Ok(s) => Some(s),
        Err(err) => {
            tracing::debug!(error = %err, "portable metadata serialization failed");
            None
        }
    }
}

/// Strips volatile/provider-opaque keys (signatures, server response IDs, encrypted blobs) from
/// `provider_meta_json` while preserving portable thinking text, attachments, usage, and safe
/// `continuation_segments` fields.
#[must_use]
pub fn sanitize_portable_meta(raw: Option<&str>) -> Option<String> {
    scrub_portable_meta_json(raw, true, ThreadExportOptions::default())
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

fn format_exported_thread_json_with_options(
    thread: ThreadSummary,
    nodes: Vec<NodeRecord>,
    options: ThreadExportOptions,
    exported_at_ms: i64,
) -> BistreResult<String> {
    let exported_nodes: Vec<ExportedNode> = nodes
        .into_iter()
        .map(|node| ExportedNode {
            id: node.id,
            parent_id: node.parent_id,
            role: node.role,
            content: node.content,
            provider_meta_json: scrub_portable_meta_json(
                node.provider_meta_json.as_deref(),
                true,
                options,
            ),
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

/// Formats a single thread and its nodes as the unified v2 portable JSON chat archive
/// so `export_thread(..., "json")` round-trips cleanly through `import_threads_json`.
pub fn format_exported_thread_json(
    thread: ThreadSummary,
    nodes: Vec<NodeRecord>,
    exported_at_ms: i64,
) -> BistreResult<String> {
    format_exported_thread_json_with_options(
        thread,
        nodes,
        ThreadExportOptions::default(),
        exported_at_ms,
    )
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
        let filtered = filter_export_nodes(nodes, options);
        return format_exported_thread_json_with_options(thread, filtered, options, exported_at_ms);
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

    #[test]
    fn sanitize_and_filter_meta_handles_nested_segments_tool_calls_escaped_keys_and_non_objects()
    -> TestResult {
        use super::{
            VOLATILE_PORTABLE_META_KEYS, sanitize_portable_meta, scrub_portable_meta_json,
        };
        use crate::export::{ThreadExportOptions, filter_portable_meta_json};

        let raw = r#"{
            "server_state": "opaque-state",
            "reasoning_blocks": ["raw"],
            "reasoning_details": [{"id": "rd-1"}],
            "\u0073ignature": "drop-escaped",
            "encrypted_content": "opaque-enc",
            "thought_signature": "top-sig",
            "redacted_thinking": "redacted-blob",
            "response_id": "resp-001",
            "interaction_id": "inter-002",
            "provider_response_id": "prov-resp-003",
            "thinking_text": "reason",
            "tool_calls": [
                {"name": "read", "thought_signature": "drop", "signature": "drop2", "encrypted_content": "drop3"},
                "non-object-kept"
            ],
            "continuation_segments": [
                {"thinking_text": "nested-think", "server_state": "drop-seg", "tool_calls": [{"name": "grep", "signature": "x"}], "model_id": "m1"},
                {"signature": "only-volatile"},
                42
            ]
        }"#;
        let sanitized = sanitize_portable_meta(Some(raw)).ok_or("expected sanitized meta")?;
        let parsed: serde_json::Value = serde_json::from_str(&sanitized)?;
        for key in VOLATILE_PORTABLE_META_KEYS {
            assert!(
                parsed.get(key).is_none(),
                "expected volatile key {key} to be stripped"
            );
        }
        assert_eq!(
            parsed.pointer("/tool_calls/0/name"),
            Some(&serde_json::json!("read"))
        );
        for key in ["thought_signature", "signature", "encrypted_content"] {
            assert!(
                parsed.pointer(&format!("/tool_calls/0/{key}")).is_none(),
                "expected nested tool_call key {key} to be stripped"
            );
        }
        assert_eq!(
            parsed.pointer("/tool_calls/1"),
            Some(&serde_json::json!("non-object-kept"))
        );
        assert_eq!(
            parsed.pointer("/continuation_segments/0/model_id"),
            Some(&serde_json::json!("m1"))
        );
        assert!(
            parsed
                .pointer("/continuation_segments/0/server_state")
                .is_none()
        );
        assert!(
            parsed
                .pointer("/continuation_segments/0/tool_calls/0/signature")
                .is_none()
        );
        assert_eq!(
            parsed
                .pointer("/continuation_segments")
                .and_then(serde_json::Value::as_array)
                .map(Vec::len),
            Some(1)
        );

        let no_think_tools = ThreadExportOptions {
            branch_scope: None,
            include_thinking: false,
            include_tools: false,
        };
        let filtered = filter_portable_meta_json(Some(sanitized), no_think_tools)
            .ok_or("expected filtered meta")?;
        let direct = scrub_portable_meta_json(Some(raw), true, no_think_tools)
            .ok_or("expected direct filtered meta")?;
        assert_eq!(filtered, direct);
        let parsed_f: serde_json::Value = serde_json::from_str(&filtered)?;
        assert!(parsed_f.get("thinking_text").is_none());
        assert!(parsed_f.get("tool_calls").is_none());
        assert!(
            parsed_f
                .pointer("/continuation_segments/0/thinking_text")
                .is_none()
        );
        assert!(
            parsed_f
                .pointer("/continuation_segments/0/tool_calls")
                .is_none()
        );

        assert_eq!(sanitize_portable_meta(Some("not-json")), None);
        assert_eq!(
            sanitize_portable_meta(Some("[1,2]")).as_deref(),
            Some("[1,2]")
        );
        assert_eq!(
            filter_portable_meta_json(
                Some(r#"{"thinking_text":"only"}"#.to_owned()),
                no_think_tools
            ),
            None
        );
        Ok(())
    }
}
