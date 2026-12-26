//! Single-pass UI JSON projection helpers for `bistre-ffi` responses.

use bistre_protocol::ProviderDialect;
#[cfg(any(
    all(any(windows, target_os = "linux"), not(feature = "desktop-in-process")),
    test
))]
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, NodeRecord};
use serde_json::{Value, json};

#[cfg(any(
    all(any(windows, target_os = "linux"), not(feature = "desktop-in-process")),
    test
))]
fn write_json_err<T>(res: Result<T, serde_json::Error>) -> BistreResult<T> {
    res.map_err(|_| BistreError::new(DiagnosticKey::InternalError))
}

#[cfg(any(
    all(any(windows, target_os = "linux"), not(feature = "desktop-in-process")),
    test
))]
fn write_projected_node_json(out: &mut Vec<u8>, node: &NodeRecord) -> BistreResult<()> {
    let meta = bistre_protocol::project_node_meta_single_pass(node.provider_meta_json.as_deref());
    out.extend_from_slice(br#"{"id":"#);
    write_json_err(serde_json::to_writer(&mut *out, &node.id))?;
    out.extend_from_slice(br#","thread_id":"#);
    write_json_err(serde_json::to_writer(&mut *out, &node.thread_id))?;
    out.extend_from_slice(br#","parent_id":"#);
    write_json_err(serde_json::to_writer(&mut *out, &node.parent_id))?;
    out.extend_from_slice(br#","role":"#);
    write_json_err(serde_json::to_writer(&mut *out, &node.role))?;
    out.extend_from_slice(br#","content":"#);
    write_json_err(serde_json::to_writer(&mut *out, &node.content))?;
    out.extend_from_slice(br#","provider_meta_json":"#);
    write_json_err(serde_json::to_writer(&mut *out, &meta.slim_meta_json))?;
    out.extend_from_slice(br#","created_at_ms":"#);
    write_json_err(serde_json::to_writer(&mut *out, &node.created_at_ms))?;
    out.extend_from_slice(br#","attachments":["#);
    for (idx, a) in meta.attachments.iter().enumerate() {
        if idx > 0 {
            out.push(b',');
        }
        out.extend_from_slice(br#"{"name":"#);
        write_json_err(serde_json::to_writer(&mut *out, &a.name))?;
        out.extend_from_slice(br#","mime_type":"#);
        write_json_err(serde_json::to_writer(&mut *out, &a.mime_type))?;
        out.extend_from_slice(br#","size_bytes":"#);
        write_json_err(serde_json::to_writer(&mut *out, &a.size_bytes))?;
        out.extend_from_slice(br#","blob_rel_path":"#);
        write_json_err(serde_json::to_writer(&mut *out, &a.blob_rel_path))?;
        out.push(b'}');
    }
    out.extend_from_slice(br#"],"context_chips":["#);
    for (idx, c) in meta.context_chips.iter().enumerate() {
        if idx > 0 {
            out.push(b',');
        }
        out.extend_from_slice(br#"{"kind":"#);
        write_json_err(serde_json::to_writer(&mut *out, c.kind.as_str()))?;
        out.extend_from_slice(br#","target":"#);
        write_json_err(serde_json::to_writer(&mut *out, &c.target))?;
        out.extend_from_slice(br#","label":"#);
        write_json_err(serde_json::to_writer(&mut *out, &c.label))?;
        out.extend_from_slice(br#","truncated":"#);
        out.extend_from_slice(if c.truncated { b"true" } else { b"false" });
        out.push(b'}');
    }
    out.extend_from_slice(br#"],"interrupted":"#);
    out.extend_from_slice(if meta.interrupted { b"true" } else { b"false" });
    out.extend_from_slice(br#","truncated":"#);
    out.extend_from_slice(if meta.truncated { b"true" } else { b"false" });
    out.push(b'}');
    Ok(())
}

/// Projects typed `NodeRecord` slices decoded from binary IPC directly to UI JSON without
/// building an intermediate `serde_json::Value` DOM.
#[cfg(any(
    all(any(windows, target_os = "linux"), not(feature = "desktop-in-process")),
    test
))]
pub(crate) fn project_nodes_to_json(nodes: &[NodeRecord]) -> BistreResult<String> {
    let mut out = Vec::with_capacity(nodes.len().saturating_mul(256).saturating_add(2));
    out.push(b'[');
    for (idx, node) in nodes.iter().enumerate() {
        if idx > 0 {
            out.push(b',');
        }
        write_projected_node_json(&mut out, node)?;
    }
    out.push(b']');
    String::from_utf8(out).map_err(|_| BistreError::new(DiagnosticKey::InternalError))
}

/// Returns `true` when `method` requires FFI-side UI JSON projection.
/// Methods returning `false` can forward raw daemon JSON directly to Dart without
/// parsing into `serde_json::Value` or re-serializing.
pub(crate) fn needs_ui_projection(method: &str) -> bool {
    matches!(
        method,
        "boot_snapshot"
            | "load_thread_snapshot"
            | "append_node"
            | "send_and_stream_reply"
            | "send_and_stream_reply_with_attachments"
            | "send_and_stream_reply_with_context"
            | "edit_user_node_and_stream"
            | "edit_reply"
            | "translate_node"
            | "list_nodes"
            | "list_nodes_window"
            | "list_nodes_window_around"
            | "list_pinned_nodes"
            | "update_provider"
            | "set_provider_api_key"
            | "clear_provider_api_key"
            | "create_provider"
            | "import_provider_share_code"
            | "list_providers"
            | "resolve_indeterminate_run"
            | "list_agent_runs"
    )
}

pub(crate) fn project_ui_response(method: &str, value: &mut Value) {
    match method {
        "boot_snapshot" => {
            if let Some(providers) = value.get_mut("providers") {
                project_array(providers, project_provider_json);
            }
            if let Some(nodes) = value.get_mut("active_nodes") {
                project_array(nodes, project_node_json);
            }
            if let Some(pinned) = value.get_mut("active_pinned_nodes") {
                project_array(pinned, project_node_json);
            }
        }
        "load_thread_snapshot" => {
            if let Some(nodes) = value.get_mut("nodes") {
                project_array(nodes, project_node_json);
            }
            if let Some(pinned) = value.get_mut("pinned_nodes") {
                project_array(pinned, project_node_json);
            }
        }
        "append_node"
        | "send_and_stream_reply"
        | "send_and_stream_reply_with_attachments"
        | "send_and_stream_reply_with_context"
        | "edit_user_node_and_stream"
        | "edit_reply"
        | "translate_node" => project_node_json(value),
        "list_nodes" | "list_nodes_window" | "list_nodes_window_around" | "list_pinned_nodes" => {
            project_array(value, project_node_json);
        }
        "update_provider"
        | "set_provider_api_key"
        | "clear_provider_api_key"
        | "create_provider"
        | "import_provider_share_code" => project_provider_json(value),
        "list_providers" => project_array(value, project_provider_json),
        "resolve_indeterminate_run" => project_agent_run_json(value),
        "list_agent_runs" => project_array(value, project_agent_run_json),
        _ => {}
    }
}

fn project_array(value: &mut Value, f: fn(&mut Value)) {
    if let Some(arr) = value.as_array_mut() {
        for item in arr {
            f(item);
        }
    }
}

fn project_provider_json(value: &mut Value) {
    let Some(obj) = value.as_object_mut() else {
        return;
    };
    let raw_dialect = obj
        .get("dialect")
        .and_then(Value::as_str)
        .unwrap_or("custom_openai");
    let dialect = match raw_dialect {
        "open_ai" | "openai" => ProviderDialect::OpenAi,
        "google_gemini" | "gemini" => ProviderDialect::GoogleGemini,
        "anthropic" => ProviderDialect::Anthropic,
        _ => ProviderDialect::CustomOpenAi,
    };
    let base_url = obj
        .get("base_url")
        .and_then(Value::as_str)
        .unwrap_or_default();
    let is_local = bistre_protocol::is_loopback_url(base_url);
    let requires_api_key = bistre_protocol::requires_api_key_for_endpoint(dialect, base_url);
    obj.insert(
        "dialect".to_owned(),
        Value::String(dialect.as_str().to_owned()),
    );
    obj.insert("is_local".to_owned(), Value::Bool(is_local));
    obj.insert("requires_api_key".to_owned(), Value::Bool(requires_api_key));
}

/// Projects one `NodeRecord` JSON object for Flutter in a single JSON parse pass.
pub(crate) fn project_node_json(value: &mut Value) {
    let Some(obj) = value.as_object_mut() else {
        return;
    };
    let raw_meta = obj
        .get("provider_meta_json")
        .and_then(Value::as_str)
        .map(str::to_owned);
    let projected = bistre_protocol::project_node_meta_single_pass(raw_meta.as_deref());
    let attachments: Vec<Value> = projected
        .attachments
        .into_iter()
        .map(|a| {
            json!({
                "name": a.name,
                "mime_type": a.mime_type,
                "size_bytes": a.size_bytes,
                "blob_rel_path": a.blob_rel_path,
            })
        })
        .collect();
    let context_chips: Vec<Value> = projected
        .context_chips
        .into_iter()
        .map(|c| {
            json!({
                "kind": c.kind.as_str(),
                "target": c.target,
                "label": c.label,
                "truncated": c.truncated,
            })
        })
        .collect();
    obj.insert(
        "provider_meta_json".to_owned(),
        projected.slim_meta_json.map_or(Value::Null, Value::String),
    );
    obj.insert("attachments".to_owned(), Value::Array(attachments));
    obj.insert("context_chips".to_owned(), Value::Array(context_chips));
    obj.insert("interrupted".to_owned(), Value::Bool(projected.interrupted));
    obj.insert("truncated".to_owned(), Value::Bool(projected.truncated));
}

pub(crate) fn project_agent_run_json(value: &mut Value) {
    let Some(obj) = value.as_object_mut() else {
        return;
    };
    for (field, cap) in [
        ("partial_text_buffer", 240_usize),
        ("partial_thinking_buffer", 160_usize),
    ] {
        if let Some(s) = obj.get(field).and_then(Value::as_str) {
            let clipped: String = s.chars().take(cap).collect();
            obj.insert(field.to_owned(), Value::String(clipped));
        }
    }
}
