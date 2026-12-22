//! MCP tool schema sanitization, collision-free tool identifier mapping (`D2-2`), and rich
//! `tools/call` result parsing with bounded media attachment caps and magic-byte MIME verification
//! (`A-135`).

use std::path::Path;

use base64::Engine as _;
use bistre_protocol::StoredAttachment;
use serde_json::{Map, Value, json};

use crate::mcp::MAX_MCP_TOOL_RESULT_BYTES;

/// Maximum serialized byte length for a discovered MCP tool JSON schema (`D1-04`).
const MAX_MCP_TOOL_SCHEMA_BYTES: usize = 16 * 1024;
/// Maximum nesting depth for a discovered MCP tool JSON schema (`D1-04`).
const MAX_MCP_SCHEMA_DEPTH: usize = 12;
/// Maximum properties kept on any single JSON Schema object node (`D2-2`).
const MAX_MCP_SCHEMA_PROPERTIES: usize = 128;
/// Maximum schema object nodes visited during sanitization (`D2-2`).
const MAX_MCP_SCHEMA_NODES: usize = 1024;
use crate::mcp::mcp_support::sanitize_scalar_value;
/// Maximum wire length accepted by strict provider tool-name validators (`D2-2`).
const MAX_MCP_TOOL_NAME_WIRE_LEN: usize = 64;
/// Maximum content items scanned in one MCP `tools/call` result (`A-135`).
const MAX_MCP_CONTENT_ITEMS: usize = 256;
/// Maximum media attachments persisted from one MCP `tools/call` result (`A-135`).
pub(crate) const MAX_MCP_MEDIA_ATTACHMENTS: usize = 8;
/// Maximum decoded byte size for one MCP media blob (`16 MiB`).
const MAX_MCP_MEDIA_BLOB_BYTES: usize = 16 * 1024 * 1024;
/// Upper bound on base64 input bytes before decoding (`16 MiB` decoded).
const MAX_MCP_MEDIA_B64_BYTES: usize = (MAX_MCP_MEDIA_BLOB_BYTES / 3 + 2) * 4;

/// JSON Schema keywords kept verbatim (when value shape is valid) across `OpenAI`, Anthropic, and
/// Google Gemini function-calling dialects.
const ALLOWED_SCALAR_KEYWORDS: &[&str] = &[
    "description",
    "format",
    "pattern",
    "minimum",
    "maximum",
    "minLength",
    "maxLength",
    "minItems",
    "maxItems",
];

struct SchemaBudget {
    nodes_left: usize,
}

impl SchemaBudget {
    fn take_node(&mut self) -> bool {
        if self.nodes_left == 0 {
            return false;
        }
        self.nodes_left -= 1;
        true
    }
}

/// Sanitizes an untrusted MCP `inputSchema` for cross-provider forwarding (`D2-2`):
/// strips unsupported JSON Schema keywords (`$schema`, `$defs`, `$ref`, `additionalProperties`,
/// conditionals, annotations), normalizes nullable `type` arrays / `anyOf` / `const`, enforces
/// object root, depth, property, node, and 16 KiB serialized-size caps.
#[must_use]
pub(crate) fn sanitize_mcp_input_schema(raw: Option<Value>) -> Value {
    let fallback = || json!({ "type": "object" });
    let Some(Value::Object(root)) = raw else {
        return fallback();
    };
    if let Some(root_type) = root.get("type")
        && normalize_schema_type(root_type).as_deref() != Some("object")
    {
        return fallback();
    }
    let mut budget = SchemaBudget {
        nodes_left: MAX_MCP_SCHEMA_NODES,
    };
    let mut cleaned = sanitize_object_node(&root, 0, &mut budget);
    cleaned.insert("type".to_owned(), Value::String("object".to_owned()));
    let value = Value::Object(cleaned);
    match serde_json::to_string(&value) {
        Ok(encoded) if encoded.len() <= MAX_MCP_TOOL_SCHEMA_BYTES => value,
        _ => fallback(),
    }
}

fn sanitize_object_node(
    node: &Map<String, Value>,
    depth: usize,
    budget: &mut SchemaBudget,
) -> Map<String, Value> {
    let mut out = Map::new();
    if depth > MAX_MCP_SCHEMA_DEPTH || !budget.take_node() {
        out.insert("type".to_owned(), Value::String("object".to_owned()));
        return out;
    }
    if let Some(inner) = collapse_nullable_union(node) {
        let mut merged = sanitize_object_node(inner, depth + 1, budget);
        if let Some(desc) = node.get("description")
            && !merged.contains_key("description")
            && let Some(clean) = sanitize_scalar_value("description", desc)
        {
            merged.insert("description".to_owned(), clean);
        }
        return merged;
    }
    copy_scalar_keywords(node, &mut out);
    sanitize_properties_and_required(node, depth, budget, &mut out);
    if let Some(Value::Object(items)) = node.get("items") {
        let clean_items = sanitize_object_node(items, depth + 1, budget);
        out.insert("items".to_owned(), Value::Object(clean_items));
    }
    out
}

fn copy_scalar_keywords(node: &Map<String, Value>, out: &mut Map<String, Value>) {
    if let Some(ty) = node.get("type").and_then(normalize_schema_type) {
        out.insert("type".to_owned(), Value::String(ty));
    }
    for &key in ALLOWED_SCALAR_KEYWORDS {
        if let Some(val) = node.get(key)
            && let Some(clean) = sanitize_scalar_value(key, val)
        {
            out.insert(key.to_owned(), clean);
        }
    }
    if let Some(Value::Array(items)) = node.get("enum") {
        let clean: Vec<Value> = items
            .iter()
            .take(MAX_MCP_SCHEMA_PROPERTIES)
            .filter_map(|v| sanitize_scalar_value("enum", v))
            .collect();
        if !clean.is_empty() {
            out.insert("enum".to_owned(), Value::Array(clean));
        }
    } else if let Some(c) = node.get("const")
        && let Some(clean) = sanitize_scalar_value("const", c)
    {
        out.insert("enum".to_owned(), Value::Array(vec![clean]));
    }
}

fn sanitize_properties_and_required(
    node: &Map<String, Value>,
    depth: usize,
    budget: &mut SchemaBudget,
    out: &mut Map<String, Value>,
) {
    let mut kept_props = Map::new();
    if let Some(Value::Object(props)) = node.get("properties") {
        for (k, v) in props.iter().take(MAX_MCP_SCHEMA_PROPERTIES) {
            if let Value::Object(prop_obj) = v {
                let clean_prop = sanitize_object_node(prop_obj, depth + 1, budget);
                kept_props.insert(k.clone(), Value::Object(clean_prop));
            }
        }
        out.insert("properties".to_owned(), Value::Object(kept_props.clone()));
    }
    if let Some(Value::Array(req)) = node.get("required") {
        let clean_req: Vec<Value> = req
            .iter()
            .take(MAX_MCP_SCHEMA_PROPERTIES)
            .filter_map(Value::as_str)
            .filter(|name| kept_props.contains_key(*name))
            .map(|name| Value::String(name.to_owned()))
            .collect();
        if !clean_req.is_empty() {
            out.insert("required".to_owned(), Value::Array(clean_req));
        }
    }
}

fn normalize_schema_type(val: &Value) -> Option<String> {
    match val {
        Value::String(s) if is_valid_json_type(s) => Some(s.clone()),
        Value::Array(items) => items
            .iter()
            .filter_map(Value::as_str)
            .find(|&s| s != "null" && is_valid_json_type(s))
            .map(str::to_owned),
        _ => None,
    }
}

fn is_valid_json_type(s: &str) -> bool {
    matches!(
        s,
        "object" | "array" | "string" | "number" | "integer" | "boolean" | "null"
    )
}

fn collapse_nullable_union(node: &Map<String, Value>) -> Option<&Map<String, Value>> {
    let branches = node
        .get("anyOf")
        .or_else(|| node.get("oneOf"))
        .and_then(Value::as_array)?;
    if branches.len() != 2 {
        return None;
    }
    let first = branches.first()?.as_object()?;
    let second = branches.get(1)?.as_object()?;
    let is_null = |m: &Map<String, Value>| m.get("type").and_then(Value::as_str) == Some("null");
    if is_null(first) && !is_null(second) {
        Some(second)
    } else if is_null(second) && !is_null(first) {
        Some(first)
    } else {
        None
    }
}

/// Deterministic, collision-free wire tool name (`<= 64` ASCII `[a-zA-Z0-9_-]` chars) mapping
/// `(server_id, tool_name)` so long `mcp_<uuidv7>` IDs or long tool names never collide (`D2-2`).
#[must_use]
pub(crate) fn exposed_mcp_tool_name(server_id: &str, tool_name: &str) -> String {
    let clean_srv: String = server_id
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || *c == '_' || *c == '-')
        .collect();
    let clean_tool: String = tool_name
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || *c == '_' || *c == '-')
        .collect();
    let lossless = clean_srv == server_id
        && clean_tool == tool_name
        && !server_id.is_empty()
        && !tool_name.is_empty()
        && !server_id.contains("__")
        && !tool_name.contains("__");
    if lossless && 7 + clean_srv.len() + clean_tool.len() <= MAX_MCP_TOOL_NAME_WIRE_LEN {
        return format!("mcp__{clean_srv}__{clean_tool}");
    }
    let mut hasher = blake3::Hasher::new();
    hasher.update(b"bistre.mcp.tool_id.v1\0");
    hasher.update(
        &u64::try_from(server_id.len())
            .unwrap_or(u64::MAX)
            .to_le_bytes(),
    );
    hasher.update(server_id.as_bytes());
    hasher.update(
        &u64::try_from(tool_name.len())
            .unwrap_or(u64::MAX)
            .to_le_bytes(),
    );
    hasher.update(tool_name.as_bytes());
    let hex = hasher.finalize().to_hex();
    let digest = hex.as_str().get(..10).unwrap_or(hex.as_str());
    let srv_part: String = if clean_srv.is_empty() {
        "s".to_owned()
    } else {
        clean_srv.chars().take(18).collect()
    };
    let tool_part: String = if clean_tool.is_empty() {
        "t".to_owned()
    } else {
        clean_tool.chars().take(28).collect()
    };
    format!("mcp__{srv_part}__{tool_part}_{digest}")
}

/// Parsed rich outcome of an MCP `tools/call` invocation (`content[]` + `isError`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct McpToolCallOutput {
    pub text: String,
    pub is_error: bool,
    pub media_attachments: Vec<StoredAttachment>,
}

/// Parses an MCP `tools/call` JSON-RPC `result` object (`content[]`, `isError`), persisting up to
/// [`MAX_MCP_MEDIA_ATTACHMENTS`] verified base64 `image` / `audio` payloads into
/// `<data_dir>/attachments/` after magic-byte MIME sniffing (`A-135`), and capping text at `256 KiB`.
pub(crate) fn parse_mcp_call_result(result: &Value, data_dir: Option<&Path>) -> McpToolCallOutput {
    let is_error = result
        .get("isError")
        .or_else(|| result.get("is_error"))
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let mut text_parts: Vec<String> = Vec::new();
    let mut media_attachments: Vec<StoredAttachment> = Vec::new();

    if let Some(items) = result.get("content").and_then(Value::as_array) {
        for item in items.iter().take(MAX_MCP_CONTENT_ITEMS) {
            parse_content_item(item, data_dir, &mut text_parts, &mut media_attachments);
        }
    }

    let mut rendered = if text_parts.is_empty() {
        result.to_string()
    } else {
        text_parts.join("\n")
    };
    if rendered.len() > MAX_MCP_TOOL_RESULT_BYTES {
        let cut = rendered.floor_char_boundary(MAX_MCP_TOOL_RESULT_BYTES);
        rendered.truncate(cut);
        rendered.push_str("...[truncated_256kib]");
    }
    McpToolCallOutput {
        text: rendered,
        is_error,
        media_attachments,
    }
}

fn parse_content_item(
    item: &Value,
    data_dir: Option<&Path>,
    text_parts: &mut Vec<String>,
    media_attachments: &mut Vec<StoredAttachment>,
) {
    let kind = item.get("type").and_then(Value::as_str).unwrap_or("");
    match kind {
        "text" => {
            if let Some(t) = item.get("text").and_then(Value::as_str) {
                text_parts.push(t.to_owned());
            }
        }
        "image" | "audio" => handle_media_item(item, kind, data_dir, text_parts, media_attachments),
        "resource" => {
            if let Some(res) = item.get("resource") {
                let uri = res.get("uri").and_then(Value::as_str).unwrap_or("resource");
                if let Some(t) = res.get("text").and_then(Value::as_str) {
                    text_parts.push(format!("[Resource: {uri}]\n{t}"));
                } else {
                    text_parts.push(format!("[Binary resource: {uri}]"));
                }
            }
        }
        "resource_link" => {
            let uri = item.get("uri").and_then(Value::as_str).unwrap_or("");
            let name = item.get("name").and_then(Value::as_str).unwrap_or(uri);
            text_parts.push(format!("[Resource link: {name} ({uri})]"));
        }
        _ => text_parts.push(item.to_string()),
    }
}

fn handle_media_item(
    item: &Value,
    kind: &str,
    data_dir: Option<&Path>,
    text_parts: &mut Vec<String>,
    media_attachments: &mut Vec<StoredAttachment>,
) {
    let claimed_mime = item
        .get("mimeType")
        .or_else(|| item.get("mime_type"))
        .and_then(Value::as_str)
        .unwrap_or(if kind == "image" {
            "image/png"
        } else {
            "audio/wav"
        });
    if media_attachments.len() >= MAX_MCP_MEDIA_ATTACHMENTS {
        text_parts.push(format!("[MCP {kind} omitted: attachment cap reached]"));
        return;
    }
    if let Some(b64) = item.get("data").and_then(Value::as_str)
        && let Some(dir) = data_dir
        && let Some(att) = persist_mcp_media_blob(dir, kind, claimed_mime, b64)
    {
        text_parts.push(format!("[MCP {kind}: {} ({})]", att.name, att.mime_type));
        media_attachments.push(att);
    } else {
        text_parts.push(format!("[MCP {kind} content ({claimed_mime})]"));
    }
}

/// Decodes and persists an MCP media blob ONLY when its leading magic bytes match an expected
/// `image/*` or `audio/*` format (`A-135`), ignoring spoofed `mimeType` claims.
fn persist_mcp_media_blob(
    data_dir: &Path,
    kind: &str,
    claimed_mime: &str,
    b64: &str,
) -> Option<StoredAttachment> {
    let trimmed = b64.trim();
    if trimmed.is_empty() || trimmed.len() > MAX_MCP_MEDIA_B64_BYTES {
        return None;
    }
    let Ok(bytes) = base64::engine::general_purpose::STANDARD.decode(trimmed) else {
        return None;
    };
    if bytes.is_empty() || bytes.len() > MAX_MCP_MEDIA_BLOB_BYTES {
        return None;
    }
    let Some(sniffed) = crate::mime_sniff::sniff(&bytes) else {
        tracing::warn!(
            kind,
            claimed_mime,
            "rejected mcp media blob with unrecognized magic bytes"
        );
        return None;
    };
    let family_matches = (kind == "image" && sniffed.starts_with("image/"))
        || (kind == "audio" && sniffed.starts_with("audio/"));
    if !family_matches {
        tracing::warn!(
            kind,
            claimed_mime,
            sniffed,
            "rejected mcp media blob with mismatched magic bytes"
        );
        return None;
    }
    let ext = match crate::media_wire::extension_for(sniffed) {
        "bin" if kind == "image" => "png",
        ext => ext,
    };
    let name = format!("mcp_{kind}.{ext}");
    match crate::attachments::store_attachment_bytes(data_dir, name, sniffed.to_owned(), &bytes) {
        Ok(stored) => Some(stored),
        Err(err) => {
            tracing::warn!(key = err.key.as_key(), "mcp media result not saved");
            None
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn schema_sanitization_strips_unsupported_keywords_and_normalizes_nullable_types() {
        let raw = json!({
            "$schema": "https://json-schema.org/draft/2020-12/schema",
            "$defs": { "x": { "type": "string" } },
            "type": "object",
            "additionalProperties": false,
            "properties": {
                "query": { "type": ["string", "null"], "examples": ["rust"], "readOnly": true },
                "mode": { "const": "fast" },
                "limit": { "anyOf": [{ "type": "integer", "minimum": 1 }, { "type": "null" }], "description": "Max rows" }
            },
            "required": ["query", "ghost_missing"]
        });
        let clean = sanitize_mcp_input_schema(Some(raw));
        assert!(clean.get("$schema").is_none());
        assert!(clean.get("$defs").is_none());
        assert!(clean.get("additionalProperties").is_none());
        assert_eq!(
            clean.pointer("/properties/query/type"),
            Some(&json!("string"))
        );
        assert!(clean.pointer("/properties/query/examples").is_none());
        assert_eq!(
            clean.pointer("/properties/mode/enum"),
            Some(&json!(["fast"]))
        );
        assert_eq!(
            clean.pointer("/properties/limit/type"),
            Some(&json!("integer"))
        );
        assert_eq!(
            clean.pointer("/properties/limit/description"),
            Some(&json!("Max rows"))
        );
        assert_eq!(clean.get("required"), Some(&json!(["query"])));
    }

    #[test]
    fn exposed_tool_names_avoid_uuidv7_and_long_prefix_collisions() {
        let srv_a = "mcp_0195a000000070008000000000000001";
        let srv_b = "mcp_0195a000000070008000000000000002";
        let name_a = exposed_mcp_tool_name(srv_a, "search_issues");
        let name_b = exposed_mcp_tool_name(srv_b, "search_issues");
        assert_ne!(name_a, name_b);
        assert!(name_a.len() <= MAX_MCP_TOOL_NAME_WIRE_LEN);
        assert!(name_b.len() <= MAX_MCP_TOOL_NAME_WIRE_LEN);
        assert!(name_a.starts_with("mcp__"));
        assert_eq!(
            exposed_mcp_tool_name("srv1", "tool_00"),
            "mcp__srv1__tool_00"
        );
        let long_a = exposed_mcp_tool_name("s", "organization_repository_pull_request_create");
        let long_b = exposed_mcp_tool_name("s", "organization_repository_pull_request_update");
        assert_ne!(long_a, long_b);
        assert!(long_a.len() <= MAX_MCP_TOOL_NAME_WIRE_LEN);
    }

    #[test]
    fn mcp_media_sniffs_magic_bytes_and_caps_attachment_count()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let svg_b64 = base64::engine::general_purpose::STANDARD.encode(b"<svg onload=alert(1)>");
        let wav_b64 =
            base64::engine::general_purpose::STANDARD.encode(b"RIFF\x24\x00\x00\x00WAVEfmt ");
        let png_b64 =
            base64::engine::general_purpose::STANDARD.encode([137_u8, 80, 78, 71, 13, 10, 26, 10]);
        let spoofed = parse_mcp_call_result(
            &json!({
                "content": [
                    { "type": "image", "mimeType": "image/png", "data": svg_b64 },
                    { "type": "image", "mimeType": "image/png", "data": wav_b64 }
                ]
            }),
            Some(dir.path()),
        );
        assert_eq!(spoofed.media_attachments.len(), 0);

        let many: Vec<Value> = (0..12)
            .map(|_| json!({ "type": "image", "mimeType": "image/png", "data": png_b64 }))
            .collect();
        let capped = parse_mcp_call_result(&json!({ "content": many }), Some(dir.path()));
        assert_eq!(capped.media_attachments.len(), MAX_MCP_MEDIA_ATTACHMENTS);
        assert!(capped.text.contains("attachment cap reached"));
        Ok(())
    }
}
