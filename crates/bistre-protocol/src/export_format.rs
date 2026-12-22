//! Pure portable metadata sanitization and branch-aware thread export formatting
//! (v2 portable JSON, Markdown, and self-contained print-ready HTML5).

use crate::{BistreError, BistreResult, DiagnosticKey, NodeRecord, NodeRole, ThreadSummary};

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

const HTML_STYLES: &str = ":root{color-scheme:light}*{box-sizing:border-box}body{margin:0;padding:2rem 1.25rem;background:#faf7f2;color:#261c15;font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,'Noto Sans',sans-serif;font-size:15px;line-height:1.65}main.transcript{max-width:820px;margin:0 auto}header.doc-header{border-bottom:1px solid #dfd4c6;padding-bottom:1rem;margin-bottom:1.5rem}header.doc-header h1{margin:0 0 .35rem;font-size:1.6rem;line-height:1.25;color:#1f1610}.doc-meta{font-size:.85rem;color:#6b5a4d;display:flex;flex-wrap:wrap;gap:.75rem}article.message{background:#fffdf9;border:1px solid #e6dccf;border-radius:10px;padding:1rem 1.2rem;margin-bottom:1rem}article.message.role-user{background:#f5eee4;border-color:#dfd1bf}article.message.role-system,article.message.role-summary{background:#f6f3ee;border-style:dashed}header.msg-header{display:flex;flex-wrap:wrap;align-items:baseline;gap:.5rem .75rem;margin-bottom:.6rem;font-size:.82rem;color:#6b5a4d}.role{font-weight:700;color:#8b5014}article.message.role-user .role{color:#3d2c1e}.model,time{font-family:ui-monospace,SFMono-Regular,Menlo,Consolas,monospace;font-size:.78rem}.model{background:#efe6da;color:#4b3828;padding:.1rem .45rem;border-radius:4px}time{margin-left:auto}.msg-body{white-space:pre-wrap;word-break:break-word;overflow-wrap:anywhere}@media print{@page{margin:16mm}body{background:#fff;color:#000;padding:0;font-size:11pt;line-height:1.5}main.transcript{max-width:none}article.message,article.message.role-user,article.message.role-system,article.message.role-summary{background:#fff;border-color:#ccc;box-shadow:none;break-inside:avoid-page}header.msg-header{break-after:avoid;color:#333}.role{color:#000}.model{background:#f2f2f2;color:#222;border:1px solid #d0d0d0}}";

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

struct Turn([&'static str; 2], Option<String>, Option<String>, String);

fn collect_turns(thread: &ThreadSummary, nodes: Vec<NodeRecord>) -> Vec<Turn> {
    nodes
        .into_iter()
        .filter(|n| !(n.role == NodeRole::Assistant && n.content.trim().is_empty()))
        .map(|n| {
            let role = match n.role {
                NodeRole::User => ["You", "user"],
                NodeRole::Assistant => ["Assistant", "assistant"],
                NodeRole::System => ["System", "system"],
                NodeRole::Tool => ["Tool", "tool"],
                NodeRole::CompactionSummary => ["Summary", "summary"],
            };
            Turn(
                role,
                extract_model_id(&n, thread),
                format_utc_iso(n.created_at_ms),
                n.content.trim().to_owned(),
            )
        })
        .collect()
}

/// Formats a conversation thread and its resolved branch nodes as Markdown.
#[must_use]
pub fn format_thread_markdown(t: &ThreadSummary, nodes: Vec<NodeRecord>) -> String {
    let mut md = format!("# {}\n\n", t.title);
    for Turn([label, _], model, ts, body) in collect_turns(t, nodes) {
        md.extend(["## ", label]);
        for part in [model.as_deref(), ts.as_deref()].into_iter().flatten() {
            md.extend([" · ", part]);
        }
        md.extend(["\n\n", &body, "\n\n---\n\n"]);
    }
    md
}

/// Formats a conversation thread and its resolved branch nodes as self-contained HTML5.
#[must_use]
pub fn format_thread_html(t: &ThreadSummary, nodes: Vec<NodeRecord>) -> String {
    let title = escape_html(&t.title);
    let mut html = format!(
        "<!DOCTYPE html>\n<html lang=\"en\">\n<head>\n<meta charset=\"utf-8\">\n<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n<title>{title}</title>\n<style>{HTML_STYLES}</style>\n</head>\n<body>\n<main class=\"transcript\">\n<header class=\"doc-header\">\n<h1>{title}</h1>\n"
    );
    let (doc_model, doc_ts) = (
        trim_non_empty(t.model_id_override.as_deref()),
        format_utc_iso(t.updated_at_ms),
    );
    if doc_model.is_some() || doc_ts.is_some() {
        html.push_str("<div class=\"doc-meta\">");
        append_meta_html(&mut html, doc_model, doc_ts.as_deref());
        html.push_str("</div>\n");
    }
    html.push_str("</header>\n");
    for Turn([label, slug], model, ts, body) in collect_turns(t, nodes) {
        html.extend([
            "<article class=\"message role-",
            slug,
            "\">\n<header class=\"msg-header\">\n<span class=\"role\">",
            label,
            "</span>",
        ]);
        append_meta_html(&mut html, model.as_deref(), ts.as_deref());
        html.extend([
            "\n</header>\n<div class=\"msg-body\">",
            &escape_html(&body),
            "</div>\n</article>\n",
        ]);
    }
    html.push_str("</main>\n</body>\n</html>\n");
    html
}

fn append_meta_html(out: &mut String, model: Option<&str>, ts: Option<&str>) {
    if let Some(m) = model {
        out.extend(["<span class=\"model\">", &escape_html(m), "</span>"]);
    }
    if let Some(t) = ts {
        out.extend(["<time datetime=\"", t, "\">", t, "</time>"]);
    }
}

fn trim_non_empty(raw: Option<&str>) -> Option<&str> {
    raw.map(str::trim).filter(|s| !s.is_empty())
}

fn extract_model_id(node: &NodeRecord, thread: &ThreadSummary) -> Option<String> {
    if let Some(clean) = sanitize_portable_meta(node.provider_meta_json.as_deref())
        && let Ok(serde_json::Value::Object(map)) = serde_json::from_str(&clean)
        && let Some(val) = ["model_id", "model"]
            .into_iter()
            .find_map(|k| trim_non_empty(map.get(k).and_then(serde_json::Value::as_str)))
    {
        return Some(val.to_owned());
    }
    (node.role == NodeRole::Assistant)
        .then(|| trim_non_empty(thread.model_id_override.as_deref()).map(str::to_owned))
        .flatten()
}

fn format_utc_iso(ms: i64) -> Option<String> {
    (ms > 0).then(|| {
        let secs = ms.div_euclid(1_000);
        let (days, sod) = (secs.div_euclid(86_400), secs.rem_euclid(86_400));
        let (hour, minute, second) = (sod / 3_600, (sod % 3_600) / 60, sod % 60);
        let z = days + 719_468;
        let era = z.div_euclid(146_097);
        let doe = z - era * 146_097;
        let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365;
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
        let mp = (5 * doy + 2) / 153;
        let day = doy - (153 * mp + 2) / 5 + 1;
        let month = if mp < 10 { mp + 3 } else { mp - 9 };
        let year = yoe + era * 400 + i64::from(month <= 2);
        format!("{year:04}-{month:02}-{day:02}T{hour:02}:{minute:02}:{second:02}Z")
    })
}

fn escape_html(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    for ch in input.chars() {
        match ch {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '"' => out.push_str("&quot;"),
            '\'' => out.push_str("&#39;"),
            _ => out.push(ch),
        }
    }
    out
}
