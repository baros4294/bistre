//! Typed JSON-RPC 2.0 request, notification, parameter, and response wire types for MCP.

use bistre_protocol::ThinDeserialize;
use bistre_protocol::finish::OptStr;
use bistre_protocol::{BistreError, BistreResult};
use serde::{Serialize, ser::SerializeMap};
use serde_json::value::RawValue;
use serde_json::{Map, Value};

use crate::mcp::mcp_support::mcp_err;
use crate::mcp::{MCP_PROTOCOL_2025, MCP_PROTOCOL_2026};

/// Writes MCP parameter fields directly into an enclosing JSON object without `serde(flatten)`.
pub(crate) trait McpParams {
    fn entry_count(&self) -> usize;
    fn serialize_entries<S: SerializeMap>(&self, map: &mut S) -> Result<(), S::Error>;
}

impl<T: McpParams + ?Sized> McpParams for &T {
    fn entry_count(&self) -> usize {
        (**self).entry_count()
    }

    fn serialize_entries<S: SerializeMap>(&self, map: &mut S) -> Result<(), S::Error> {
        (**self).serialize_entries(map)
    }
}

/// Empty JSON object `{}` serialized without allocating a `Value::Object`.
#[derive(Debug, Default, Clone, Copy)]
pub(crate) struct EmptyObject;

impl Serialize for EmptyObject {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_map(Some(0))?.end()
    }
}

impl McpParams for EmptyObject {
    fn entry_count(&self) -> usize {
        0
    }

    fn serialize_entries<S: SerializeMap>(&self, _map: &mut S) -> Result<(), S::Error> {
        Ok(())
    }
}

/// Outbound JSON-RPC 2.0 request envelope.
#[derive(Serialize)]
pub(crate) struct JsonRpcRequest<'a, P: Serialize> {
    jsonrpc: &'static str,
    id: u64,
    method: &'a str,
    params: P,
}

impl<'a, P: Serialize> JsonRpcRequest<'a, P> {
    pub(crate) const fn new(id: u64, method: &'a str, params: P) -> Self {
        Self {
            jsonrpc: "2.0",
            id,
            method,
            params,
        }
    }
}

/// Outbound JSON-RPC 2.0 notification envelope (no `id`, optional `params`).
#[derive(Serialize)]
pub(crate) struct JsonRpcNotification<'a, P: Serialize = ()> {
    jsonrpc: &'static str,
    method: &'a str,
    #[serde(skip_serializing_if = "Option::is_none")]
    params: Option<P>,
}

impl<'a> JsonRpcNotification<'a, ()> {
    pub(crate) const fn bare(method: &'a str) -> Self {
        Self {
            jsonrpc: "2.0",
            method,
            params: None,
        }
    }
}

#[cfg(feature = "desktop-host")]
impl<'a, P: Serialize> JsonRpcNotification<'a, P> {
    pub(crate) const fn with_params(method: &'a str, params: P) -> Self {
        Self {
            jsonrpc: "2.0",
            method,
            params: Some(params),
        }
    }
}

/// Inbound JSON-RPC 2.0 response envelope keeping `result` and `error` as raw JSON slices
/// until the caller deserializes only the fields it needs.
#[derive(Debug, Clone, Default, ThinDeserialize)]
pub(crate) struct JsonRpcResponse {
    #[thin_serde(default)]
    pub(crate) id: Option<Box<RawValue>>,
    #[thin_serde(default)]
    pub(crate) result: Option<Box<RawValue>>,
    #[thin_serde(default)]
    pub(crate) error: Option<Box<RawValue>>,
}

#[derive(Default, ThinDeserialize)]
#[thin_serde(default, bound(deserialize = "'de: 'a"))]
struct JsonRpcErrorBody<'a> {
    #[thin_serde(deserialize_with = "deserialize_opt_i64")]
    code: Option<i64>,
    message: OptStr<'a>,
}

fn deserialize_opt_i64<'de, D: serde::Deserializer<'de>>(d: D) -> Result<Option<i64>, D::Error> {
    struct OptI64Visitor;
    impl<'de> serde::de::Visitor<'de> for OptI64Visitor {
        type Value = Option<i64>;

        fn expecting(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
            f.write_str("an optional integer")
        }

        fn visit_i64<E: serde::de::Error>(self, v: i64) -> Result<Self::Value, E> {
            Ok(Some(v))
        }

        fn visit_u64<E: serde::de::Error>(self, v: u64) -> Result<Self::Value, E> {
            Ok(match i64::try_from(v) {
                Ok(n) => Some(n),
                Err(_) => None,
            })
        }

        fn visit_f64<E: serde::de::Error>(self, _v: f64) -> Result<Self::Value, E> {
            Ok(None)
        }

        fn visit_bool<E: serde::de::Error>(self, _v: bool) -> Result<Self::Value, E> {
            Ok(None)
        }

        fn visit_str<E: serde::de::Error>(self, _v: &str) -> Result<Self::Value, E> {
            Ok(None)
        }

        fn visit_none<E: serde::de::Error>(self) -> Result<Self::Value, E> {
            Ok(None)
        }

        fn visit_unit<E: serde::de::Error>(self) -> Result<Self::Value, E> {
            Ok(None)
        }

        fn visit_seq<A: serde::de::SeqAccess<'de>>(
            self,
            mut seq: A,
        ) -> Result<Self::Value, A::Error> {
            while seq.next_element::<serde::de::IgnoredAny>()?.is_some() {}
            Ok(None)
        }

        fn visit_map<A: serde::de::MapAccess<'de>>(
            self,
            mut map: A,
        ) -> Result<Self::Value, A::Error> {
            while map
                .next_entry::<serde::de::IgnoredAny, serde::de::IgnoredAny>()?
                .is_some()
            {}
            Ok(None)
        }
    }
    d.deserialize_any(OptI64Visitor)
}

/// Formats a JSON-RPC error code and optional message into a [`BistreError`].
pub(crate) fn format_rpc_error(code: i64, message: Option<&str>) -> BistreError {
    let mut detail = format!("mcp_rpc_error_{code}");
    if let Some(msg) = message
        .map(crate::finish::sanitize_reason)
        .filter(|m| !m.is_empty())
    {
        detail.push_str(";reason=");
        detail.push_str(&msg);
    }
    mcp_err(detail)
}

/// Parses a raw JSON-RPC `error` object slice into a [`BistreError`].
pub(crate) fn rpc_error_from_raw(raw: &RawValue) -> BistreError {
    match serde_json::from_str::<JsonRpcErrorBody<'_>>(raw.get()) {
        Ok(err) => format_rpc_error(err.code.unwrap_or(-32000), err.message.as_deref()),
        Err(_) => format_rpc_error(-32000, None),
    }
}

impl JsonRpcResponse {
    /// Returns `true` only when the response carries an integer `id` matching `expected_id`.
    pub(crate) fn matches_id(&self, expected_id: u64) -> bool {
        self.id.as_deref().is_some_and(
            |raw| matches!(raw.get().trim().parse::<u64>(), Ok(id) if id == expected_id),
        )
    }

    /// Fails closed when the JSON-RPC response contains an `error` member.
    pub(crate) fn into_result(self) -> BistreResult<Self> {
        if let Some(err) = self.error.as_deref() {
            return Err(rpc_error_from_raw(err));
        }
        Ok(self)
    }

    /// Decodes a JSON-RPC response envelope from raw JSON text.
    pub(crate) fn from_json_str(text: &str) -> BistreResult<Self> {
        serde_json::from_str::<Self>(text).map_err(|_| mcp_err("mcp_json"))
    }
}

#[derive(Debug, Clone, Copy, Serialize)]
struct ClientInfo {
    name: &'static str,
    version: &'static str,
}

#[derive(Debug, Clone, Copy, Serialize)]
struct TasksExtensionCap {
    #[serde(rename = "io.modelcontextprotocol/tasks")]
    tasks: EmptyObject,
}

#[derive(Debug, Clone, Copy, Serialize)]
struct ClientCapabilities {
    extensions: TasksExtensionCap,
}

/// Legacy `initialize` request `params` shared by HTTP and stdio MCP handshakes.
#[derive(Debug, Clone, Copy, Serialize)]
pub(crate) struct InitParams {
    #[serde(rename = "protocolVersion")]
    protocol_version: &'static str,
    capabilities: EmptyObject,
    #[serde(rename = "clientInfo")]
    client_info: ClientInfo,
}

impl InitParams {
    pub(crate) const fn legacy() -> Self {
        Self {
            protocol_version: MCP_PROTOCOL_2025,
            capabilities: EmptyObject,
            client_info: ClientInfo {
                name: "Bistre",
                version: crate::CORE_VERSION,
            },
        }
    }
}

/// The `_meta` every modern `2026-07-28` request carries.
#[derive(Debug, Clone, Copy, Serialize)]
pub(crate) struct ModernMeta {
    #[serde(rename = "io.modelcontextprotocol/protocolVersion")]
    protocol_version: &'static str,
    #[serde(rename = "io.modelcontextprotocol/clientInfo")]
    client_info: ClientInfo,
    #[serde(rename = "io.modelcontextprotocol/clientCapabilities")]
    client_capabilities: ClientCapabilities,
}

impl ModernMeta {
    pub(crate) const fn current() -> Self {
        Self {
            protocol_version: MCP_PROTOCOL_2026,
            client_info: ClientInfo {
                name: "Bistre",
                version: crate::CORE_VERSION,
            },
            client_capabilities: ClientCapabilities {
                extensions: TasksExtensionCap { tasks: EmptyObject },
            },
        }
    }
    fn serialize_entries<S: SerializeMap>(&self, map: &mut S) -> Result<(), S::Error> {
        map.serialize_entry(
            "io.modelcontextprotocol/protocolVersion",
            self.protocol_version,
        )?;
        map.serialize_entry("io.modelcontextprotocol/clientInfo", &self.client_info)?;
        map.serialize_entry(
            "io.modelcontextprotocol/clientCapabilities",
            &self.client_capabilities,
        )
    }
}

/// Wraps typed params with modern `2026-07-28` `_meta` without intermediate `Value` trees.
pub(crate) struct WithModernMeta<P: McpParams> {
    meta: ModernMeta,
    params: P,
}

impl<P: McpParams> WithModernMeta<P> {
    pub(crate) const fn new(params: P) -> Self {
        Self {
            meta: ModernMeta::current(),
            params,
        }
    }
}

impl WithModernMeta<EmptyObject> {
    pub(crate) const fn empty() -> Self {
        Self::new(EmptyObject)
    }
}

impl<P: McpParams> Serialize for WithModernMeta<P> {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let mut map = serializer.serialize_map(Some(1 + self.params.entry_count()))?;
        map.serialize_entry("_meta", &self.meta)?;
        self.params.serialize_entries(&mut map)?;
        map.end()
    }
}

/// Wraps typed params with optional modern `_meta` based on the negotiated session era.
pub(crate) struct SessionParams<P: McpParams> {
    meta: Option<ModernMeta>,
    params: P,
}

impl<P: McpParams> SessionParams<P> {
    pub(crate) const fn new(modern: bool, params: P) -> Self {
        Self {
            meta: if modern {
                Some(ModernMeta::current())
            } else {
                None
            },
            params,
        }
    }
}

impl<P: McpParams> Serialize for SessionParams<P> {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let len = usize::from(self.meta.is_some()) + self.params.entry_count();
        let mut map = serializer.serialize_map(Some(len))?;
        if let Some(meta) = &self.meta {
            map.serialize_entry("_meta", meta)?;
        }
        self.params.serialize_entries(&mut map)?;
        map.end()
    }
}

/// Typed `tools/list` pagination parameters.
#[derive(Debug, Clone, Copy, Serialize)]
pub(crate) struct ToolsListParams<'a> {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) cursor: Option<&'a str>,
}

impl McpParams for ToolsListParams<'_> {
    fn entry_count(&self) -> usize {
        usize::from(self.cursor.is_some())
    }

    fn serialize_entries<S: SerializeMap>(&self, map: &mut S) -> Result<(), S::Error> {
        if let Some(cursor) = self.cursor {
            map.serialize_entry("cursor", cursor)?;
        }
        Ok(())
    }
}

#[derive(Debug, Clone, Copy, Serialize)]
struct ListenNotifications {
    #[serde(rename = "toolsListChanged")]
    tools_list_changed: bool,
}

/// Typed `subscriptions/listen` parameters requesting `toolsListChanged`.
#[derive(Debug, Clone, Copy, Serialize)]
pub(crate) struct ListenParams {
    notifications: ListenNotifications,
}

impl ListenParams {
    pub(crate) const fn tools_list_changed() -> Self {
        Self {
            notifications: ListenNotifications {
                tools_list_changed: true,
            },
        }
    }
}

impl McpParams for ListenParams {
    fn entry_count(&self) -> usize {
        1
    }

    fn serialize_entries<S: SerializeMap>(&self, map: &mut S) -> Result<(), S::Error> {
        map.serialize_entry("notifications", &self.notifications)
    }
}

/// Typed `tools/call` parameters.
#[derive(Serialize)]
pub(crate) struct ToolCallParams<'a> {
    pub(crate) name: &'a str,
    pub(crate) arguments: &'a Value,
}

impl McpParams for ToolCallParams<'_> {
    fn entry_count(&self) -> usize {
        2
    }

    fn serialize_entries<S: SerializeMap>(&self, map: &mut S) -> Result<(), S::Error> {
        map.serialize_entry("name", self.name)?;
        map.serialize_entry("arguments", self.arguments)
    }
}

struct MrtrMeta<'a> {
    base: Option<ModernMeta>,
    request_state: &'a str,
    input_responses: &'a Map<String, Value>,
}

impl Serialize for MrtrMeta<'_> {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let len = if self.base.is_some() { 5 } else { 2 };
        let mut map = serializer.serialize_map(Some(len))?;
        if let Some(base) = &self.base {
            base.serialize_entries(&mut map)?;
        }
        map.serialize_entry("io.modelcontextprotocol/requestState", self.request_state)?;
        map.serialize_entry(
            "io.modelcontextprotocol/inputResponses",
            self.input_responses,
        )?;
        map.end()
    }
}

/// Typed `tools/call` parameters carrying resumed `MRTR` `_meta` state and responses (`D2-4`).
#[derive(Serialize)]
pub(crate) struct MrtrToolCallParams<'a> {
    #[serde(rename = "_meta")]
    meta: MrtrMeta<'a>,
    name: &'a str,
    arguments: &'a Value,
}

impl<'a> MrtrToolCallParams<'a> {
    pub(crate) const fn new(
        modern: bool,
        name: &'a str,
        arguments: &'a Value,
        request_state: &'a str,
        input_responses: &'a Map<String, Value>,
    ) -> Self {
        Self {
            meta: MrtrMeta {
                base: if modern {
                    Some(ModernMeta::current())
                } else {
                    None
                },
                request_state,
                input_responses,
            },
            name,
            arguments,
        }
    }
}

/// Typed `tasks/get` and `tasks/cancel` parameters.
#[derive(Debug, Clone, Copy, Serialize)]
pub(crate) struct TaskIdParams<'a> {
    #[serde(rename = "taskId")]
    pub(crate) task_id: &'a str,
}

impl McpParams for TaskIdParams<'_> {
    fn entry_count(&self) -> usize {
        1
    }

    fn serialize_entries<S: SerializeMap>(&self, map: &mut S) -> Result<(), S::Error> {
        map.serialize_entry("taskId", self.task_id)
    }
}

/// Appends a length-prefixed byte slice to a `blake3::Hasher` for collision-free fingerprints.
pub(crate) fn hash_len_prefixed(hasher: &mut blake3::Hasher, bytes: &[u8]) {
    hasher.update(&u64::try_from(bytes.len()).unwrap_or(u64::MAX).to_le_bytes());
    hasher.update(bytes);
}
