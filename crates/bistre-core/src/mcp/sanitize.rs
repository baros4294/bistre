//! MCP tool schema sanitization, collision-free tool identifier mapping (`D2-2`), and rich
//! `tools/call` result parsing with bounded media attachment caps and magic-byte MIME verification.

use std::path::Path;

use base64::Engine as _;
use bistre_protocol::finish::{OptBool, OptStr};
use bistre_protocol::{BistreResult, StoredAttachment};
use serde::Deserialize;
use serde_json::value::RawValue;
use serde_json::{Map, Value};

use crate::mcp::MAX_MCP_TOOL_RESULT_BYTES;
use crate::mcp::mcp_support::mcp_err;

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
/// Maximum content items scanned in one MCP `tools/call` result.
const MAX_MCP_CONTENT_ITEMS: usize = 256;
/// Maximum media attachments persisted from one MCP `tools/call` result.
pub(crate) const MAX_MCP_MEDIA_ATTACHMENTS: usize = 8;
/// Maximum decoded byte size for one MCP media blob (`16 MiB`).
const MAX_MCP_MEDIA_BLOB_BYTES: usize = 16 * 1024 * 1024;
/// Upper bound on base64 input bytes before decoding (`16 MiB` decoded).
const MAX_MCP_MEDIA_B64_BYTES: usize = (MAX_MCP_MEDIA_BLOB_BYTES / 3 + 2) * 4;

/// JSON Schema keywords kept verbatim (when value shape is valid) across `OpenAI`, Anthropic, and
/// Google Gemini function-calling dialects.
const ALLOWED_SCALAR_KEYWORDS: &str =
    "description format pattern minimum maximum minLength maxLength minItems maxItems";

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
    let fallback = || {
        let mut obj = Map::with_capacity(1);
        obj.insert("type".to_owned(), Value::String("object".to_owned()));
        Value::Object(obj)
    };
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
    for key in ALLOWED_SCALAR_KEYWORDS.split_ascii_whitespace() {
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

#[derive(Default)]
struct BoundedContent<'a>(Vec<&'a RawValue>);

impl<'de: 'a, 'a> Deserialize<'de> for BoundedContent<'a> {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct ContentVisitor;
        impl<'de> serde::de::Visitor<'de> for ContentVisitor {
            type Value = BoundedContent<'de>;
            fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str("an optional content array")
            }
            fn visit_seq<A: serde::de::SeqAccess<'de>>(
                self,
                mut seq: A,
            ) -> Result<Self::Value, A::Error> {
                let mut items = Vec::new();
                while items.len() < MAX_MCP_CONTENT_ITEMS {
                    let Some(item) = seq.next_element::<&'de RawValue>()? else {
                        return Ok(BoundedContent(items));
                    };
                    items.push(item);
                }
                while seq.next_element::<serde::de::IgnoredAny>()?.is_some() {}
                Ok(BoundedContent(items))
            }
            fn visit_bool<E>(self, _: bool) -> Result<Self::Value, E> {
                Ok(BoundedContent::default())
            }
            fn visit_i64<E>(self, _: i64) -> Result<Self::Value, E> {
                Ok(BoundedContent::default())
            }
            fn visit_u64<E>(self, _: u64) -> Result<Self::Value, E> {
                Ok(BoundedContent::default())
            }
            fn visit_f64<E>(self, _: f64) -> Result<Self::Value, E> {
                Ok(BoundedContent::default())
            }
            fn visit_str<E>(self, _: &str) -> Result<Self::Value, E> {
                Ok(BoundedContent::default())
            }
            fn visit_unit<E>(self) -> Result<Self::Value, E> {
                Ok(BoundedContent::default())
            }
            fn visit_none<E>(self) -> Result<Self::Value, E> {
                Ok(BoundedContent::default())
            }
            fn visit_some<D2: serde::Deserializer<'de>>(
                self,
                d: D2,
            ) -> Result<Self::Value, D2::Error> {
                d.deserialize_any(self)
            }
            fn visit_map<A: serde::de::MapAccess<'de>>(
                self,
                mut map: A,
            ) -> Result<Self::Value, A::Error> {
                while map
                    .next_entry::<serde::de::IgnoredAny, serde::de::IgnoredAny>()?
                    .is_some()
                {}
                Ok(BoundedContent::default())
            }
        }
        deserializer.deserialize_any(ContentVisitor)
    }
}

#[derive(Default, bistre_protocol::MapDeserialize)]
#[serde(default, bound(deserialize = "'de: 'a"))]
struct McpCallResultWire<'a> {
    #[serde(rename = "isError")]
    is_error_camel: OptBool,
    is_error: OptBool,
    content: BoundedContent<'a>,
}

#[derive(Default, bistre_protocol::MapDeserialize)]
#[serde(default, bound(deserialize = "'de: 'a"))]
struct ContentItemWire<'a> {
    #[serde(rename = "type")]
    kind: OptStr<'a>,
    text: OptStr<'a>,
    #[serde(rename = "mimeType")]
    mime_type_camel: OptStr<'a>,
    mime_type: OptStr<'a>,
    data: OptStr<'a>,
    uri: OptStr<'a>,
    name: OptStr<'a>,
    resource: Option<&'a RawValue>,
}

#[derive(Default, bistre_protocol::MapDeserialize)]
#[serde(default, bound(deserialize = "'de: 'a"))]
struct ResourceWire<'a> {
    uri: OptStr<'a>,
    text: OptStr<'a>,
}

/// Parses an MCP `tools/call` raw JSON-RPC `result` (`content[]`, `isError`) without building a
/// `serde_json::Value` DOM, persisting up to [`MAX_MCP_MEDIA_ATTACHMENTS`] verified base64
/// `image` / `audio` payloads into `<data_dir>/attachments/` after magic-byte MIME sniffing, and
/// capping text at `256 KiB`.
pub(crate) fn parse_mcp_call_result_raw(
    raw: &RawValue,
    data_dir: Option<&Path>,
) -> BistreResult<McpToolCallOutput> {
    let raw_str = raw.get();
    let wire = if raw_str.trim_start().starts_with('{') {
        serde_json::from_str::<McpCallResultWire<'_>>(raw_str).map_err(|_| mcp_err("mcp_json"))?
    } else {
        serde_json::from_str::<serde::de::IgnoredAny>(raw_str).map_err(|_| mcp_err("mcp_json"))?;
        McpCallResultWire::default()
    };
    let is_error = wire.is_error_camel.0.or(wire.is_error.0).unwrap_or(false);
    let mut text_parts: Vec<String> = Vec::new();
    let mut media_attachments: Vec<StoredAttachment> = Vec::new();

    for item_raw in wire.content.0 {
        parse_content_item(item_raw, data_dir, &mut text_parts, &mut media_attachments);
    }

    let mut rendered = if text_parts.is_empty() {
        if raw_str.len() > MAX_MCP_TOOL_RESULT_BYTES {
            let cut = raw_str.floor_char_boundary(MAX_MCP_TOOL_RESULT_BYTES);
            let prefix = raw_str.get(..cut).unwrap_or(raw_str);
            return Ok(McpToolCallOutput {
                text: format!("{prefix}...[truncated_256kib]"),
                is_error,
                media_attachments,
            });
        }
        raw_str.to_owned()
    } else {
        text_parts.join("\n")
    };
    if rendered.len() > MAX_MCP_TOOL_RESULT_BYTES {
        let cut = rendered.floor_char_boundary(MAX_MCP_TOOL_RESULT_BYTES);
        rendered.truncate(cut);
        rendered.push_str("...[truncated_256kib]");
    }
    Ok(McpToolCallOutput {
        text: rendered,
        is_error,
        media_attachments,
    })
}

fn parse_content_item(
    item_raw: &RawValue,
    data_dir: Option<&Path>,
    text_parts: &mut Vec<String>,
    media_attachments: &mut Vec<StoredAttachment>,
) {
    let raw_str = item_raw.get();
    let item = if raw_str.trim_start().starts_with('{') {
        crate::ok_opt(serde_json::from_str::<ContentItemWire<'_>>(raw_str)).unwrap_or_default()
    } else {
        ContentItemWire::default()
    };
    let kind = item.kind.as_deref().unwrap_or("");
    match kind {
        "text" => {
            if let Some(t) = item.text.as_deref() {
                text_parts.push(t.to_owned());
            }
        }
        "image" | "audio" => {
            handle_media_item(&item, kind, data_dir, text_parts, media_attachments);
        }
        "resource" => {
            if let Some(res_raw) = item.resource {
                let res_str = res_raw.get();
                let res = if res_str.trim_start().starts_with('{') {
                    crate::ok_opt(serde_json::from_str::<ResourceWire<'_>>(res_str))
                        .unwrap_or_default()
                } else {
                    ResourceWire::default()
                };
                let uri = res.uri.as_deref().unwrap_or("resource");
                if let Some(t) = res.text.as_deref() {
                    text_parts.push(format!("[Resource: {uri}]\n{t}"));
                } else {
                    text_parts.push(format!("[Binary resource: {uri}]"));
                }
            }
        }
        "resource_link" => {
            let uri = item.uri.as_deref().unwrap_or("");
            let name = item.name.as_deref().unwrap_or(uri);
            text_parts.push(format!("[Resource link: {name} ({uri})]"));
        }
        _ => text_parts.push(compact_raw_json(raw_str)),
    }
}

fn handle_media_item(
    item: &ContentItemWire<'_>,
    kind: &str,
    data_dir: Option<&Path>,
    text_parts: &mut Vec<String>,
    media_attachments: &mut Vec<StoredAttachment>,
) {
    let claimed_mime = item
        .mime_type_camel
        .as_deref()
        .or_else(|| item.mime_type.as_deref())
        .unwrap_or(if kind == "image" {
            "image/png"
        } else {
            "audio/wav"
        });
    if media_attachments.len() >= MAX_MCP_MEDIA_ATTACHMENTS {
        text_parts.push(format!("[MCP {kind} omitted: attachment cap reached]"));
        return;
    }
    if let Some(b64) = item.data.as_deref()
        && let Some(dir) = data_dir
        && let Some(att) = persist_mcp_media_blob(dir, kind, claimed_mime, b64)
    {
        text_parts.push(format!("[MCP {kind}: {} ({})]", att.name, att.mime_type));
        media_attachments.push(att);
    } else {
        text_parts.push(format!("[MCP {kind} content ({claimed_mime})]"));
    }
}

fn compact_raw_json(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    let mut in_string = false;
    let mut escaped = false;
    for ch in raw.chars() {
        if in_string {
            out.push(ch);
            if escaped {
                escaped = false;
            } else if ch == '\\' {
                escaped = true;
            } else if ch == '"' {
                in_string = false;
            }
        } else if ch == '"' {
            in_string = true;
            out.push(ch);
        } else if !ch.is_ascii_whitespace() {
            out.push(ch);
        }
    }
    out
}

/// Decodes and persists an MCP media blob ONLY when its leading magic bytes match an expected
/// `image/*` or `audio/*` format, ignoring spoofed `mimeType` claims.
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
    crate::events::ok_or_warn(
        crate::attachments::store_attachment_bytes(data_dir, name, sniffed.to_owned(), &bytes),
        "mcp media result not saved",
    )
}

#[cfg(test)]
#[path = "sanitize_proptest_tests.rs"]
mod tests;
