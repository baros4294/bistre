//! Daemon RPC envelopes, durable cursor event records, and event stream framing types.

use serde::Serialize;

use crate::{BistreError, DiagnosticKey};

use super::EngineEvent;

/// Monotonically ordered persisted event envelope enabling lossless IPC / FGS resume (`resume_after_cursor`).
#[derive(Debug, Clone, Serialize, bistre_protocol_macros::MapDeserialize)]
pub struct CursorEventRecord {
    pub cursor: u64,
    pub thread_id: Option<String>,
    pub event: Box<serde_json::value::RawValue>,
    pub created_at_ms: i64,
}

impl PartialEq for CursorEventRecord {
    fn eq(&self, other: &Self) -> bool {
        self.cursor == other.cursor
            && self.thread_id == other.thread_id
            && self.event.get() == other.event.get()
            && self.created_at_ms == other.created_at_ms
    }
}

impl Eq for CursorEventRecord {}

#[derive(bistre_protocol_macros::MapDeserialize)]
struct EventKindTag<'a> {
    #[serde(default, borrow)]
    kind: Option<std::borrow::Cow<'a, str>>,
}

impl CursorEventRecord {
    /// Serializes `event` into a raw JSON envelope without deserializing it back.
    pub fn from_event(
        cursor: u64,
        thread_id: Option<String>,
        event: &EngineEvent,
        created_at_ms: i64,
    ) -> crate::BistreResult<Self> {
        let raw = serde_json::value::to_raw_value(event).map_err(|_| {
            BistreError::with_detail(DiagnosticKey::InternalError, "event_serialize")
        })?;
        Ok(Self {
            cursor,
            thread_id,
            event: raw,
            created_at_ms,
        })
    }

    /// Extracts the top-level `"kind"` discriminator from the raw JSON event payload.
    #[must_use]
    pub fn event_kind(&self) -> Option<std::borrow::Cow<'_, str>> {
        match serde_json::from_str::<EventKindTag<'_>>(self.event.get()) {
            Ok(tag) => tag.kind,
            Err(_) => None,
        }
    }

    /// Parses the top-level `"kind"` discriminator from a JSON string, validating JSON syntax.
    pub fn parse_event_kind(
        raw_json: &str,
    ) -> Result<Option<std::borrow::Cow<'_, str>>, serde_json::Error> {
        serde_json::from_str::<EventKindTag<'_>>(raw_json).map(|tag| tag.kind)
    }
}

/// Event-stream cursor paired with a monotonic epoch (`daemon_epoch + storage_epoch`).
/// Whenever the epoch changes (database swap or daemon restart/wipe), cursors from the prior
/// epoch are reset rather than taking `max`.
#[derive(
    Debug,
    Clone,
    Copy,
    Default,
    PartialEq,
    Eq,
    Hash,
    Serialize,
    bistre_protocol_macros::MapDeserialize,
)]
pub struct EventStreamCursor {
    #[serde(default)]
    pub epoch: u64,
    pub cursor: u64,
}

/// Current local IPC wire protocol version exchanged in every daemon RPC and event frame.
/// Version 4 uses compact binary wire framing (`bistre_protocol::binary_ipc`) including native
/// raw-byte request bodies (`FrameKind::RpcRequestBin`) and binary blob/clipboard responses.
/// Older daemons fail closed with immediate protocol mismatch handling.
pub const IPC_PROTOCOL_VERSION: u32 = 4;

/// One call from `LocalIpcEngine` to `bistre-daemon`: an `EngineClient` method by name, with its
/// arguments as a JSON array in parameter order and an optional raw binary body.
#[derive(Debug, Clone, Serialize, bistre_protocol_macros::MapDeserialize)]
pub struct DaemonRpcRequest {
    #[serde(default)]
    pub protocol_version: u32,
    pub request_id: u64,
    pub method: String,
    #[serde(default)]
    pub params: Box<serde_json::value::RawValue>,
    #[serde(skip)]
    pub binary_body: Option<Vec<u8>>,
}

impl PartialEq for DaemonRpcRequest {
    fn eq(&self, other: &Self) -> bool {
        self.protocol_version == other.protocol_version
            && self.request_id == other.request_id
            && self.method == other.method
            && self.params.get() == other.params.get()
            && self.binary_body == other.binary_body
    }
}

impl Eq for DaemonRpcRequest {}

/// The daemon's answer to one [`DaemonRpcRequest`]: the method's value, compact binary payload,
/// or its error.
#[derive(Debug, Clone, Serialize, bistre_protocol_macros::MapDeserialize)]
pub struct DaemonRpcResponse {
    #[serde(default)]
    pub protocol_version: u32,
    pub request_id: u64,
    #[serde(default)]
    pub payload: Box<serde_json::value::RawValue>,
    pub error: Option<BistreError>,
    #[serde(skip)]
    pub binary_payload: Option<crate::BinaryRpcPayload>,
}

impl DaemonRpcResponse {
    /// Constructs a successful response carrying a raw JSON payload.
    #[must_use]
    pub const fn ok_json(request_id: u64, payload: Box<serde_json::value::RawValue>) -> Self {
        Self {
            protocol_version: IPC_PROTOCOL_VERSION,
            request_id,
            payload,
            error: None,
            binary_payload: None,
        }
    }

    /// Constructs a successful response carrying a typed compact binary payload.
    #[must_use]
    pub fn ok_binary(request_id: u64, binary_payload: crate::BinaryRpcPayload) -> Self {
        Self {
            protocol_version: IPC_PROTOCOL_VERSION,
            request_id,
            payload: Box::default(),
            error: None,
            binary_payload: Some(binary_payload),
        }
    }

    /// Constructs an error response carrying a typed [`BistreError`].
    #[must_use]
    pub fn from_error(request_id: u64, error: BistreError) -> Self {
        Self {
            protocol_version: IPC_PROTOCOL_VERSION,
            request_id,
            payload: Box::default(),
            error: Some(error),
            binary_payload: None,
        }
    }

    /// Returns the raw JSON payload string, serializing binary payloads on demand and propagating
    /// any RPC error.
    pub fn into_payload_json(self) -> crate::BistreResult<String> {
        if let Some(err) = self.error {
            return Err(err);
        }
        if let Some(bin) = self.binary_payload {
            return bin.to_json_string();
        }
        Ok(self.payload.get().to_owned())
    }
}

impl PartialEq for DaemonRpcResponse {
    fn eq(&self, other: &Self) -> bool {
        self.protocol_version == other.protocol_version
            && self.request_id == other.request_id
            && self.payload.get() == other.payload.get()
            && self.error == other.error
            && self.binary_payload == other.binary_payload
    }
}

impl Eq for DaemonRpcResponse {}

/// One frame of the daemon's event stream. `daemon_epoch` identifies the daemon process instance
/// monotonically across restarts; `cursor` is the durable event log position the app has seen
/// through (a reconnect replays what was logged after it); `event` is `None` for the initial
/// stream-ready handshake and periodic liveness heartbeats.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, bistre_protocol_macros::MapDeserialize)]
pub struct DaemonEventFrame {
    #[serde(default)]
    pub protocol_version: u32,
    #[serde(default)]
    pub daemon_epoch: u64,
    pub cursor: u64,
    pub event: Option<EngineEvent>,
}

/// Engine event paired with its optional daemon envelope metadata (`daemon_epoch`, `event_seq`).
/// Preserves monotonic daemon cursor ordering separately from payload fields like
/// `SubagentMailboxUpdated.seq`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, bistre_protocol_macros::MapDeserialize)]
pub struct SequencedEngineEvent {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub daemon_epoch: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub event_seq: Option<u64>,
    pub event: EngineEvent,
}
