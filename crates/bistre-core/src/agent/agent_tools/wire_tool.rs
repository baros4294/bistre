//! Typed, zero-copy outbound wire tool definitions backed by shared canonical raw JSON schemas.

use std::fmt;
use std::sync::Arc;

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, ProviderDialect};
use serde::Serialize;
use serde::ser::SerializeMap as _;
use serde_json::{Map, Value, value::RawValue};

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

    /// Validates that `value` is a JSON object schema and encodes it into a shared canonical fragment.
    pub fn try_from_value(value: &Value) -> BistreResult<Self> {
        if !value.is_object() {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "wire_schema_not_object",
            ));
        }
        let raw = serde_json::value::to_raw_value(value).map_err(|_| {
            BistreError::with_detail(DiagnosticKey::InvalidInput, "wire_schema_encode_failed")
        })?;
        Ok(Self(WireSchemaInner::Shared(Arc::from(raw))))
    }

    /// Parses and canonicalizes a JSON object schema string, failing closed with a structured error.
    pub fn decode_json_object(raw: &str) -> BistreResult<Self> {
        if raw.trim().is_empty() {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "wire_schema_empty",
            ));
        }
        let value: Value = serde_json::from_str(raw).map_err(|_| {
            BistreError::with_detail(DiagnosticKey::InvalidInput, "wire_schema_invalid_json")
        })?;
        Self::try_from_value(&value)
    }

    /// Parses and canonicalizes a JSON object schema string into a shared raw JSON fragment.
    pub fn from_json_str(raw: &str) -> Result<Self, serde_json::Error> {
        let value: Value = serde_json::from_str(raw)?;
        if !value.is_object() {
            return Err(serde::de::Error::custom(
                "wire tool schema must be a JSON object",
            ));
        }
        let encoded = serde_json::value::to_raw_value(&value)?;
        Ok(Self(WireSchemaInner::Shared(Arc::from(encoded))))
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

    /// Decodes a wire tool-call argument payload, failing closed with a structured error on
    /// malformed JSON or non-object roots. Empty/whitespace input decodes as an empty object.
    pub fn decode_arguments_json(raw: &str) -> BistreResult<Map<String, Value>> {
        if raw.trim().is_empty() {
            return Ok(Map::new());
        }
        let parsed: Value = serde_json::from_str(raw).map_err(|_| {
            BistreError::with_detail(DiagnosticKey::InvalidInput, "wire_tool_args_invalid_json")
        })?;
        match parsed {
            Value::Object(map) => Ok(map),
            _ => Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "wire_tool_args_not_object",
            )),
        }
    }

    /// Converts typed wire tools to `serde_json::Value` entries, failing closed on encoding error.
    pub fn try_to_values(tools: &[Self]) -> BistreResult<Vec<Value>> {
        let mut out = Vec::with_capacity(tools.len());
        for tool in tools {
            let value = bistre_protocol::to_json_value(tool).map_err(|_| {
                BistreError::with_detail(DiagnosticKey::InvalidInput, "wire_tool_encode_failed")
            })?;
            out.push(value);
        }
        Ok(out)
    }

    /// Converts typed wire tools to `serde_json::Value` entries at replay-protocol boundaries.
    #[must_use]
    pub fn to_values(tools: &[Self]) -> Vec<Value> {
        let mut out = Vec::with_capacity(tools.len());
        for tool in tools {
            match bistre_protocol::to_json_value(tool) {
                Ok(value) => out.push(value),
                Err(err) => {
                    tracing::warn!(%err, tool = tool.name(), "failed to encode wire tool to JSON value");
                }
            }
        }
        out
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
#[path = "wire_tool_tests.rs"]
mod tests;
