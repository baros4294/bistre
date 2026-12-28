//! Typed, zero-copy outbound wire tool definitions backed by shared canonical raw JSON schemas.

use std::fmt;
use std::sync::Arc;

use bistre_protocol::ProviderDialect;
use serde::Serialize;
use serde::ser::SerializeMap as _;
use serde_json::Value;
use serde_json::value::RawValue;

use crate::context::mcp_defer::ANTHROPIC_TOOL_SEARCH_BM25;
use crate::mcp::mcp_wire::EmptyObject;

const DEFAULT_OBJECT_JSON: &str = r#"{"properties":{},"type":"object"}"#;

#[derive(Clone)]
enum WireSchemaInner {
    DefaultObject,
    Shared(Arc<RawValue>),
}

/// Shared, immutable JSON schema fragment serialized verbatim without re-encoding a DOM tree.
///
/// Invariant: every constructor guarantees compact, lexicographically key-sorted JSON so wire
/// serialization and canonical BLAKE3 digests match `serde_json::Value` (`BTreeMap`) byte-for-byte.
#[derive(Clone)]
pub struct WireSchema(WireSchemaInner);

impl WireSchema {
    /// Returns the shared canonical empty-object schema `{"properties":{},"type":"object"}`.
    #[must_use]
    pub const fn default_object() -> Self {
        Self(WireSchemaInner::DefaultObject)
    }

    /// Converts a `serde_json::Value` schema into a shared canonical raw JSON fragment.
    #[must_use]
    pub fn from_value(value: &Value) -> Self {
        match serde_json::value::to_raw_value(value) {
            Ok(raw) => Self(WireSchemaInner::Shared(Arc::from(raw))),
            Err(err) => {
                tracing::warn!(%err, "failed to encode tool parameter schema; falling back to empty object");
                Self::default_object()
            }
        }
    }

    /// Parses and canonicalizes a JSON schema string into a shared raw JSON fragment.
    pub fn from_json_str(raw: &str) -> Result<Self, serde_json::Error> {
        let value: Value = serde_json::from_str(raw)?;
        Ok(Self::from_value(&value))
    }

    /// Returns the underlying compact canonical JSON slice.
    #[must_use]
    pub fn as_str(&self) -> &str {
        match &self.0 {
            WireSchemaInner::DefaultObject => DEFAULT_OBJECT_JSON,
            WireSchemaInner::Shared(raw) => raw.get(),
        }
    }
}

impl Default for WireSchema {
    fn default() -> Self {
        Self::default_object()
    }
}

impl PartialEq for WireSchema {
    fn eq(&self, other: &Self) -> bool {
        self.as_str() == other.as_str()
    }
}

impl Eq for WireSchema {}

impl fmt::Debug for WireSchema {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_tuple("WireSchema").field(&self.as_str()).finish()
    }
}

impl Serialize for WireSchema {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        match &self.0 {
            WireSchemaInner::DefaultObject => {
                let mut map = serializer.serialize_map(Some(2))?;
                map.serialize_entry("properties", &EmptyObject)?;
                map.serialize_entry("type", "object")?;
                map.end()
            }
            WireSchemaInner::Shared(raw) => raw.serialize(serializer),
        }
    }
}

/// Shared function-tool metadata backing dialect-formatted wire tool entries.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WireFunctionDef {
    pub name: Arc<str>,
    pub description: Arc<str>,
    pub parameters: WireSchema,
}

impl WireFunctionDef {
    #[must_use]
    pub fn new(
        name: impl Into<Arc<str>>,
        description: impl Into<Arc<str>>,
        parameters: WireSchema,
    ) -> Self {
        Self {
            name: name.into(),
            description: description.into(),
            parameters,
        }
    }
}

impl Serialize for WireFunctionDef {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let mut map = serializer.serialize_map(Some(3))?;
        map.serialize_entry("description", &*self.description)?;
        map.serialize_entry("name", &*self.name)?;
        map.serialize_entry("parameters", &self.parameters)?;
        map.end()
    }
}

/// Closed, dialect-typed outbound wire tool entry.
///
/// Field serialization order is lexicographical so every variant serializes byte-for-byte
/// identically to `serde_json::Value` (`BTreeMap`) and hashes directly via BLAKE3.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum WireTool {
    /// `OpenAI` Responses and Google Gemini Interactions function tool.
    OpenAiFunction(WireFunctionDef),
    /// Anthropic Messages function tool (active or deferred MCP tool).
    AnthropicFunction {
        def: WireFunctionDef,
        defer_loading: bool,
    },
    /// Anthropic native BM25 tool search server tool.
    AnthropicToolSearch {
        kind: &'static str,
        name: &'static str,
    },
    /// `OpenAI`-compatible Chat Completions function tool (`CustomOpenAi`).
    CustomOpenAiFunction(WireFunctionDef),
}

impl WireTool {
    /// Formats a pre-built [`WireFunctionDef`] for `dialect`, returning `None` for
    /// `ProviderDialect::Unknown`.
    #[must_use]
    pub fn from_def(dialect: ProviderDialect, def: WireFunctionDef) -> Option<Self> {
        match dialect {
            ProviderDialect::OpenAi | ProviderDialect::GoogleGemini => {
                Some(Self::OpenAiFunction(def))
            }
            ProviderDialect::Anthropic => Some(Self::AnthropicFunction {
                def,
                defer_loading: false,
            }),
            ProviderDialect::CustomOpenAi => Some(Self::CustomOpenAiFunction(def)),
            ProviderDialect::Unknown => None,
        }
    }

    /// Formats a function tool for `dialect`, returning `None` for `ProviderDialect::Unknown`.
    #[must_use]
    pub fn for_dialect(
        dialect: ProviderDialect,
        name: impl Into<Arc<str>>,
        description: impl Into<Arc<str>>,
        parameters: WireSchema,
    ) -> Option<Self> {
        Self::from_def(dialect, WireFunctionDef::new(name, description, parameters))
    }

    #[must_use]
    pub fn openai(
        name: impl Into<Arc<str>>,
        description: impl Into<Arc<str>>,
        parameters: WireSchema,
    ) -> Self {
        Self::OpenAiFunction(WireFunctionDef::new(name, description, parameters))
    }

    #[must_use]
    pub fn anthropic(
        name: impl Into<Arc<str>>,
        description: impl Into<Arc<str>>,
        parameters: WireSchema,
    ) -> Self {
        Self::AnthropicFunction {
            def: WireFunctionDef::new(name, description, parameters),
            defer_loading: false,
        }
    }

    /// Wraps a pre-built [`WireFunctionDef`] as an Anthropic deferred MCP tool (`defer_loading: true`).
    #[must_use]
    pub const fn anthropic_deferred_def(def: WireFunctionDef) -> Self {
        Self::AnthropicFunction {
            def,
            defer_loading: true,
        }
    }

    #[must_use]
    pub fn anthropic_deferred(
        name: impl Into<Arc<str>>,
        description: impl Into<Arc<str>>,
        parameters: WireSchema,
    ) -> Self {
        Self::anthropic_deferred_def(WireFunctionDef::new(name, description, parameters))
    }

    #[must_use]
    pub const fn anthropic_tool_search() -> Self {
        Self::AnthropicToolSearch {
            kind: ANTHROPIC_TOOL_SEARCH_BM25,
            name: "tool_search",
        }
    }

    #[must_use]
    pub fn custom_openai(
        name: impl Into<Arc<str>>,
        description: impl Into<Arc<str>>,
        parameters: WireSchema,
    ) -> Self {
        Self::CustomOpenAiFunction(WireFunctionDef::new(name, description, parameters))
    }

    /// Returns the declared wire tool name without probing JSON maps.
    #[must_use]
    pub fn name(&self) -> &str {
        match self {
            Self::OpenAiFunction(def)
            | Self::AnthropicFunction { def, .. }
            | Self::CustomOpenAiFunction(def) => &def.name,
            Self::AnthropicToolSearch { name, .. } => name,
        }
    }

    /// Returns the underlying function definition when this entry is a function tool.
    #[must_use]
    pub const fn function_def(&self) -> Option<&WireFunctionDef> {
        match self {
            Self::OpenAiFunction(def)
            | Self::AnthropicFunction { def, .. }
            | Self::CustomOpenAiFunction(def) => Some(def),
            Self::AnthropicToolSearch { .. } => None,
        }
    }

    /// Returns `true` for Anthropic deferred MCP tools (`defer_loading: true`).
    #[must_use]
    pub const fn is_deferred(&self) -> bool {
        matches!(
            self,
            Self::AnthropicFunction {
                defer_loading: true,
                ..
            }
        )
    }

    /// Converts typed wire tools to `serde_json::Value` entries at replay-protocol boundaries.
    #[must_use]
    pub fn to_values(tools: &[Self]) -> Vec<Value> {
        tools
            .iter()
            .filter_map(|tool| crate::ok_opt(bistre_protocol::to_json_value(tool)))
            .collect()
    }
}

impl Serialize for WireTool {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        match self {
            Self::OpenAiFunction(def) => {
                let mut map = serializer.serialize_map(Some(4))?;
                map.serialize_entry("description", &*def.description)?;
                map.serialize_entry("name", &*def.name)?;
                map.serialize_entry("parameters", &def.parameters)?;
                map.serialize_entry("type", "function")?;
                map.end()
            }
            Self::AnthropicFunction { def, defer_loading } => {
                let len = if *defer_loading { 4 } else { 3 };
                let mut map = serializer.serialize_map(Some(len))?;
                if *defer_loading {
                    map.serialize_entry("defer_loading", &true)?;
                }
                map.serialize_entry("description", &*def.description)?;
                map.serialize_entry("input_schema", &def.parameters)?;
                map.serialize_entry("name", &*def.name)?;
                map.end()
            }
            Self::AnthropicToolSearch { kind, name } => {
                let mut map = serializer.serialize_map(Some(2))?;
                map.serialize_entry("name", name)?;
                map.serialize_entry("type", kind)?;
                map.end()
            }
            Self::CustomOpenAiFunction(def) => {
                let mut map = serializer.serialize_map(Some(2))?;
                map.serialize_entry("function", def)?;
                map.serialize_entry("type", "function")?;
                map.end()
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use bistre_protocol::replay::digest_canonical_json_slice;
    use serde_json::json;

    #[test]
    fn wire_tool_serializes_byte_identically_across_all_four_dialects()
    -> Result<(), serde_json::Error> {
        let params_val = json!({
            "type": "object",
            "properties": {
                "path": { "type": "string" },
                "limit": { "type": "integer" }
            },
            "required": ["path"]
        });
        let schema = WireSchema::from_value(&params_val);

        let cases = [
            (
                WireTool::openai("read", "Read a file", schema.clone()),
                json!({
                    "type": "function",
                    "name": "read",
                    "description": "Read a file",
                    "parameters": params_val
                }),
            ),
            (
                WireTool::anthropic("read", "Read a file", schema.clone()),
                json!({
                    "name": "read",
                    "description": "Read a file",
                    "input_schema": params_val
                }),
            ),
            (
                WireTool::anthropic_deferred("mcp__db__query", "Run SQL", schema.clone()),
                json!({
                    "name": "mcp__db__query",
                    "description": "Run SQL",
                    "input_schema": params_val,
                    "defer_loading": true
                }),
            ),
            (
                WireTool::anthropic_tool_search(),
                json!({
                    "type": ANTHROPIC_TOOL_SEARCH_BM25,
                    "name": "tool_search"
                }),
            ),
            (
                WireTool::custom_openai("read", "Read a file", schema),
                json!({
                    "type": "function",
                    "function": {
                        "name": "read",
                        "description": "Read a file",
                        "parameters": params_val
                    }
                }),
            ),
        ];

        for (typed, expected_value) in &cases {
            assert_eq!(
                serde_json::to_string(typed)?,
                serde_json::to_string(expected_value)?
            );
        }

        let typed_slice: Vec<WireTool> = cases.iter().map(|(t, _)| t.clone()).collect();
        let value_slice: Vec<Value> = cases.iter().map(|(_, v)| v.clone()).collect();
        let converted = WireTool::to_values(&typed_slice);
        assert_eq!(converted, value_slice);
        assert_eq!(
            serde_json::to_string(&converted)?,
            serde_json::to_string(&value_slice)?
        );
        assert_eq!(
            crate::engine::run_machine::hash_tools_wire(Some(&typed_slice)),
            digest_canonical_json_slice(&value_slice)
        );
        Ok(())
    }

    #[test]
    fn default_object_schema_matches_legacy_json_bytes() -> Result<(), serde_json::Error> {
        let default_schema = WireSchema::default_object();
        let legacy = json!({"type": "object", "properties": {}});
        assert_eq!(
            serde_json::to_string(&default_schema)?,
            serde_json::to_string(&legacy)?
        );
        Ok(())
    }

    #[test]
    fn wire_function_def_canonical_json_and_blake3_match_value_bytes()
    -> Result<(), serde_json::Error> {
        let params_val = json!({
            "type": "object",
            "properties": {
                "path": { "type": "string" },
                "limit": { "type": "integer" }
            },
            "required": ["path"]
        });
        let defs = vec![
            WireFunctionDef::new("read", "Read a file", WireSchema::from_value(&params_val)),
            WireFunctionDef::new("noop", "No arguments", WireSchema::default_object()),
        ];
        let legacy_values = vec![
            json!({
                "name": "read",
                "description": "Read a file",
                "parameters": params_val
            }),
            json!({
                "name": "noop",
                "description": "No arguments",
                "parameters": { "type": "object", "properties": {} }
            }),
        ];
        let encoded_defs = serde_json::to_string(&defs)?;
        let encoded_values = serde_json::to_string(&legacy_values)?;
        assert_eq!(encoded_defs, encoded_values);
        assert!(
            encoded_defs
                .starts_with(r#"[{"description":"Read a file","name":"read","parameters":"#)
        );
        assert_eq!(
            bistre_protocol::replay::digest_canonical_json_bytes(encoded_defs.as_bytes()),
            digest_canonical_json_slice(&legacy_values)
        );
        Ok(())
    }

    #[test]
    fn catalog_wire_tools_match_legacy_value_output_across_all_dialects()
    -> Result<(), serde_json::Error> {
        let params_val = json!({
            "type": "object",
            "properties": { "query": { "type": "string" } },
            "required": ["query"]
        });
        let schema = WireSchema::from_value(&params_val);
        let mut catalog = crate::agent_tools::ActiveToolCatalog {
            canonical_schemas: vec![
                WireFunctionDef::new("mcp_call", "Call MCP tool", WireSchema::default_object()),
                WireFunctionDef::new(
                    "mcp_schema",
                    "Inspect MCP schema",
                    WireSchema::default_object(),
                ),
                WireFunctionDef::new(
                    "mcp_search",
                    "Search MCP tools",
                    WireSchema::default_object(),
                ),
                WireFunctionDef::new("read", "Read a file", schema.clone()),
            ],
            ..crate::agent_tools::ActiveToolCatalog::default()
        };
        catalog.deferred_mcp_schemas.insert(
            "mcp__db__query".to_owned(),
            WireFunctionDef::new("mcp__db__query", "Run SQL", schema),
        );
        // Compile-time proof that ActiveToolCatalog stores WireFunctionDef, not serde_json::Value.
        let canonical_defs: &[WireFunctionDef] = &catalog.canonical_schemas;
        let deferred_defs: &std::collections::HashMap<String, WireFunctionDef> =
            &catalog.deferred_mcp_schemas;
        assert_eq!(canonical_defs.len(), 4);
        assert_eq!(deferred_defs.len(), 1);

        let openai_expected = vec![
            json!({"type": "function", "name": "mcp_call", "description": "Call MCP tool", "parameters": {"type": "object", "properties": {}}}),
            json!({"type": "function", "name": "mcp_schema", "description": "Inspect MCP schema", "parameters": {"type": "object", "properties": {}}}),
            json!({"type": "function", "name": "mcp_search", "description": "Search MCP tools", "parameters": {"type": "object", "properties": {}}}),
            json!({"type": "function", "name": "read", "description": "Read a file", "parameters": params_val}),
        ];
        let anthropic_expected = vec![
            json!({"name": "read", "description": "Read a file", "input_schema": params_val}),
            json!({"type": ANTHROPIC_TOOL_SEARCH_BM25, "name": "tool_search"}),
            json!({"name": "mcp__db__query", "description": "Run SQL", "input_schema": params_val, "defer_loading": true}),
        ];
        let custom_expected = vec![
            json!({"type": "function", "function": {"name": "mcp_call", "description": "Call MCP tool", "parameters": {"type": "object", "properties": {}}}}),
            json!({"type": "function", "function": {"name": "mcp_schema", "description": "Inspect MCP schema", "parameters": {"type": "object", "properties": {}}}}),
            json!({"type": "function", "function": {"name": "mcp_search", "description": "Search MCP tools", "parameters": {"type": "object", "properties": {}}}}),
            json!({"type": "function", "function": {"name": "read", "description": "Read a file", "parameters": params_val}}),
        ];

        assert_eq!(
            serde_json::to_string(&catalog.wire_tools_for_dialect(ProviderDialect::OpenAi))?,
            serde_json::to_string(&openai_expected)?
        );
        assert_eq!(
            serde_json::to_string(&catalog.wire_tools_for_dialect(ProviderDialect::GoogleGemini))?,
            serde_json::to_string(&openai_expected)?
        );
        assert_eq!(
            serde_json::to_string(&catalog.wire_tools_for_dialect(ProviderDialect::Anthropic))?,
            serde_json::to_string(&anthropic_expected)?
        );
        assert_eq!(
            serde_json::to_string(&catalog.wire_tools_for_dialect(ProviderDialect::CustomOpenAi))?,
            serde_json::to_string(&custom_expected)?
        );
        assert_eq!(
            catalog.wire_tools_for_dialect(ProviderDialect::Unknown),
            [] as [WireTool; 0]
        );
        Ok(())
    }
}
