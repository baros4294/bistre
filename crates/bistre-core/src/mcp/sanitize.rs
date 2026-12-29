//! MCP tool schema sanitization and collision-free tool identifier mapping (`D2-2`), re-exporting
//! rich `tools/call` output parsing from `sanitize_output`.

use serde_json::{Map, Value};

use crate::mcp::mcp_support::sanitize_scalar_value;

#[cfg(test)]
pub(crate) use super::sanitize_output::MAX_MCP_MEDIA_ATTACHMENTS;
pub use super::sanitize_output::McpToolCallOutput;
pub(crate) use super::sanitize_output::parse_mcp_call_result_raw;

/// Maximum serialized byte length for a discovered MCP tool JSON schema (`D1-04`).
const MAX_MCP_TOOL_SCHEMA_BYTES: usize = 16 * 1024;
/// Maximum nesting depth for a discovered MCP tool JSON schema (`D1-04`).
const MAX_MCP_SCHEMA_DEPTH: usize = 12;
/// Maximum properties kept on any single JSON Schema object node (`D2-2`).
const MAX_MCP_SCHEMA_PROPERTIES: usize = 128;
/// Maximum schema object nodes visited during sanitization (`D2-2`).
const MAX_MCP_SCHEMA_NODES: usize = 1024;
/// Maximum wire length accepted by strict provider tool-name validators (`D2-2`).
const MAX_MCP_TOOL_NAME_WIRE_LEN: usize = 64;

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
        Ok(encoded) => {
            tracing::debug!(
                bytes = encoded.len(),
                cap = MAX_MCP_TOOL_SCHEMA_BYTES,
                "mcp inputSchema exceeded serialized byte cap; falling back to empty object"
            );
            fallback()
        }
        Err(err) => {
            tracing::debug!(%err, "mcp inputSchema failed serialization; falling back to empty object");
            fallback()
        }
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

#[cfg(test)]
#[path = "sanitize_proptest_tests.rs"]
mod tests;
