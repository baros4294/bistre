//! Single-pass UI JSON projection helpers for `bistre-ffi` responses.

use bistre_protocol::ProviderDialect;
use serde_json::{Value, json};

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
