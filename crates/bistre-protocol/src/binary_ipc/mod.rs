//! Compact, safe binary wire codec for local daemon IPC frames.
//!
//! Replaces JSON-over-IPC envelopes on all RPC and event-stream connections with explicit
//! 1-byte opcodes, fixed-width little-endian scalars, and length-prefixed UTF-8/byte slices.

mod events;
mod history;
mod record_codecs;
mod snapshot_fields;
#[cfg(test)]
mod snapshot_tests;
mod snapshots;
#[cfg(test)]
mod tests;
mod wire;

use serde::Deserialize;

use crate::{BistreError, BistreResult, DaemonRpcRequest, DaemonRpcResponse, DiagnosticKey};

pub use events::RawDaemonEventFrame;
pub use history::{
    ProjectedNodeAttachment, ProjectedNodeRecord, decode_node_records, decode_projected_node,
    decode_projected_nodes, decode_thread_summaries, decode_thread_summary, decode_tree_outline,
    encode_node_records, encode_projected_node, encode_projected_nodes, encode_thread_summaries,
    encode_thread_summary, encode_tree_outline,
};
pub(crate) use history::{
    read_projected_nodes, write_projected_attachments, write_projected_nodes,
};
pub use record_codecs::{
    BinaryRpcPayload, decode_assistant, decode_assistants, decode_background_tasks,
    decode_checkpoints, decode_default_models, decode_health, decode_linux_clipboard,
    decode_opt_background_task, decode_opt_goal, decode_opt_raw_bytes, decode_opt_steering_message,
    decode_projected_agent_run, decode_projected_agent_runs, decode_projected_provider,
    decode_projected_providers, decode_settings, decode_steering_message, decode_steering_messages,
    decode_thread_node_summary, decode_todos, encode_assistant, encode_assistants,
    encode_background_tasks, encode_checkpoints, encode_default_models, encode_health,
    encode_linux_clipboard, encode_opt_background_task, encode_opt_goal, encode_opt_raw_bytes,
    encode_opt_steering_message, encode_projected_agent_run, encode_projected_agent_runs,
    encode_projected_provider, encode_projected_providers, encode_settings,
    encode_steering_message, encode_steering_messages, encode_thread_node_summary, encode_todos,
};
pub use snapshot_fields::{
    AGENT_RUN_PARTIAL_TEXT_MAX_CHARS, AGENT_RUN_PARTIAL_THINKING_MAX_CHARS,
    ProjectedProviderProfile, clip_chars, truncate_chars_in_place, write_background_task,
    write_search_hits, write_todo_item,
};
pub(crate) use snapshot_fields::{read_settings_wire, write_settings_wire};
pub use snapshots::{
    ProjectedBootSnapshot, ProjectedThreadSnapshot, SNAPSHOT_BIN_VERSION,
    boot_snapshot_event_cursor, decode_boot_snapshot_ui, decode_thread_snapshot_ui,
    encode_boot_snapshot_ui, encode_thread_snapshot_ui,
};
pub use wire::{BinReader, BinWriter};
pub(crate) use wire::{WireErr, WireResult, decode_err, frame_len_err};

/// Maximum retained scratch buffer capacity after encoding one frame (`256 KiB`).
pub const MAX_RETAINED_SCRATCH_BYTES: usize = 256 * 1024;

/// Idle scratch buffer threshold (`16 KiB`); buffers larger than this shrink when a stream goes idle.
pub const IDLE_SCRATCH_SHRINK_BYTES: usize = 16 * 1024;

/// 1-byte wire opcode identifying each binary IPC frame kind.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub enum FrameKind {
    RpcRequest = 0x01,
    RpcResponse = 0x02,
    EventHeartbeat = 0x03,
    EventDeltaBatch = 0x04,
    EventThinkingDelta = 0x05,
    EventNodeCommitted = 0x06,
    EventRunStarted = 0x07,
    EventRunFinished = 0x08,
    EventStreamRestored = 0x09,
    EventToolExecutionUpdated = 0x0A,
    EventDiagnosticRaised = 0x0B,
    EventDraftSaved = 0x0C,
    EventSteeringQueueChanged = 0x0D,
    EventContextStateInvalidated = 0x0E,
    EventJsonFallback = 0x0F,
    RpcRequestBin = 0x80,
}

impl FrameKind {
    pub(crate) const fn from_byte(raw: u8) -> Option<Self> {
        match raw {
            0x01 => Some(Self::RpcRequest),
            0x02 => Some(Self::RpcResponse),
            0x03 => Some(Self::EventHeartbeat),
            0x04 => Some(Self::EventDeltaBatch),
            0x05 => Some(Self::EventThinkingDelta),
            0x06 => Some(Self::EventNodeCommitted),
            0x07 => Some(Self::EventRunStarted),
            0x08 => Some(Self::EventRunFinished),
            0x09 => Some(Self::EventStreamRestored),
            0x0A => Some(Self::EventToolExecutionUpdated),
            0x0B => Some(Self::EventDiagnosticRaised),
            0x0C => Some(Self::EventDraftSaved),
            0x0D => Some(Self::EventSteeringQueueChanged),
            0x0E => Some(Self::EventContextStateInvalidated),
            0x0F => Some(Self::EventJsonFallback),
            0x80 => Some(Self::RpcRequestBin),
            _ => None,
        }
    }
}

/// Binary response status discriminator inside `FrameKind::RpcResponse`.
const RESP_STATUS_OK_JSON: u8 = 0;
const RESP_STATUS_ERR: u8 = 1;

/// Wire codec trait implemented by all local IPC frame types (`DaemonRpcRequest`,
/// `DaemonRpcResponse`, `DaemonEventFrame`).
pub trait BinaryIpcFrame: Sized {
    /// Appends the compact binary representation of `self` to `out`.
    fn encode_binary(&self, out: &mut Vec<u8>) -> BistreResult<()>;

    /// Decodes `self` from a complete, validated frame byte slice.
    fn decode_binary(bytes: &[u8]) -> BistreResult<Self>;
}

/// Decodes a canonical `DiagnosticKey` string without allocating, mapping forward-version
/// keys to [`DiagnosticKey::Unknown`].
pub(crate) fn parse_diagnostic_key(raw: &str) -> DiagnosticKey {
    let de = serde::de::value::StrDeserializer::<serde::de::value::Error>::new(raw);
    match DiagnosticKey::deserialize(de) {
        Ok(key) => key,
        Err(_) => DiagnosticKey::Unknown,
    }
}

/// Encodes one RPC request directly from borrowed slices into `out` without allocating a
/// `DaemonRpcRequest` or running `serde_json`.
pub fn encode_rpc_request_parts(
    out: &mut Vec<u8>,
    protocol_version: u32,
    request_id: u64,
    method: &str,
    params_json: &str,
) -> BistreResult<()> {
    out.reserve(
        21_usize
            .saturating_add(method.len())
            .saturating_add(params_json.len()),
    );
    let mut w = BinWriter::new(out);
    w.write_u8(FrameKind::RpcRequest as u8);
    w.write_u32(protocol_version);
    w.write_u64(request_id);
    w.write_str(method)?;
    w.write_str(params_json)
}

/// Encodes one RPC request carrying a raw binary body directly from borrowed slices into `out`
/// with zero JSON or base64 encoding of `binary_body`.
pub fn encode_rpc_request_bin_parts(
    out: &mut Vec<u8>,
    protocol_version: u32,
    request_id: u64,
    method: &str,
    params_json: &str,
    binary_body: &[u8],
) -> BistreResult<()> {
    out.reserve(
        25_usize
            .saturating_add(method.len())
            .saturating_add(params_json.len())
            .saturating_add(binary_body.len()),
    );
    let mut w = BinWriter::new(out);
    w.write_u8(FrameKind::RpcRequestBin as u8);
    w.write_u32(protocol_version);
    w.write_u64(request_id);
    w.write_str(method)?;
    w.write_str(params_json)?;
    w.write_bytes(binary_body)
}

fn decode_rpc_request_wire(bytes: &[u8]) -> WireResult<DaemonRpcRequest> {
    let mut r = BinReader::new(bytes);
    let kind = r.u8()?;
    let has_binary_body = if kind == FrameKind::RpcRequest as u8 {
        false
    } else if kind == FrameKind::RpcRequestBin as u8 {
        true
    } else {
        return Err(WireErr);
    };
    let protocol_version = r.u32()?;
    let request_id = r.u64()?;
    let method = r.string()?;
    let params_str = r.string()?;
    let binary_body = if has_binary_body {
        Some(r.bytes()?.to_vec())
    } else {
        None
    };
    r.finish_ok()?;
    let params = serde_json::value::RawValue::from_string(params_str).map_err(|_| WireErr)?;
    Ok(DaemonRpcRequest {
        protocol_version,
        request_id,
        method,
        params,
        binary_body,
    })
}

impl BinaryIpcFrame for DaemonRpcRequest {
    fn encode_binary(&self, out: &mut Vec<u8>) -> BistreResult<()> {
        if let Some(body) = self.binary_body.as_deref() {
            encode_rpc_request_bin_parts(
                out,
                self.protocol_version,
                self.request_id,
                &self.method,
                self.params.get(),
                body,
            )
        } else {
            encode_rpc_request_parts(
                out,
                self.protocol_version,
                self.request_id,
                &self.method,
                self.params.get(),
            )
        }
    }

    fn decode_binary(bytes: &[u8]) -> BistreResult<Self> {
        decode_rpc_request_wire(bytes).map_err(|_| decode_err())
    }
}

fn decode_rpc_response_wire(bytes: &[u8]) -> WireResult<DaemonRpcResponse> {
    let mut r = BinReader::new(bytes);
    if r.u8()? != FrameKind::RpcResponse as u8 {
        return Err(WireErr);
    }
    let protocol_version = r.u32()?;
    let request_id = r.u64()?;
    let status = r.u8()?;
    let resp = match status {
        RESP_STATUS_OK_JSON => {
            let raw = r.string()?;
            let payload = serde_json::value::RawValue::from_string(raw).map_err(|_| WireErr)?;
            DaemonRpcResponse {
                protocol_version,
                request_id,
                payload,
                error: None,
                binary_payload: None,
            }
        }
        RESP_STATUS_ERR => {
            let key = parse_diagnostic_key(r.str()?);
            let detail_code = r.opt_string()?;
            DaemonRpcResponse {
                protocol_version,
                request_id,
                payload: Box::default(),
                error: Some(BistreError {
                    key,
                    detail_code,
                    retry_meta: None,
                }),
                binary_payload: None,
            }
        }
        tag => DaemonRpcResponse {
            protocol_version,
            request_id,
            payload: Box::default(),
            error: None,
            binary_payload: Some(
                BinaryRpcPayload::from_wire_tag(tag, r.bytes()?.to_vec()).map_err(|_| WireErr)?,
            ),
        },
    };
    r.finish_ok()?;
    Ok(resp)
}

impl BinaryIpcFrame for DaemonRpcResponse {
    fn encode_binary(&self, out: &mut Vec<u8>) -> BistreResult<()> {
        let mut w = BinWriter::new(out);
        if let Some(err) = &self.error {
            let key = err.key.as_key();
            let detail = err.detail_code.as_deref();
            w.reserve(
                19_usize
                    .saturating_add(key.len())
                    .saturating_add(detail.map_or(0, |d| 4_usize.saturating_add(d.len()))),
            );
            w.write_u8(FrameKind::RpcResponse as u8);
            w.write_u32(self.protocol_version);
            w.write_u64(self.request_id);
            w.write_u8(RESP_STATUS_ERR);
            return w
                .str(key)
                .and_then(|()| w.opt_str(detail))
                .map_err(|_| frame_len_err());
        }
        if let Some(payload) = &self.binary_payload {
            let (tag, bytes) = payload.wire_tag_and_bytes();
            w.reserve(18_usize.saturating_add(bytes.len()));
            w.write_u8(FrameKind::RpcResponse as u8);
            w.write_u32(self.protocol_version);
            w.write_u64(self.request_id);
            w.write_u8(tag);
            w.bytes(bytes).map_err(|_| frame_len_err())
        } else {
            let raw = self.payload.get();
            w.reserve(18_usize.saturating_add(raw.len()));
            w.write_u8(FrameKind::RpcResponse as u8);
            w.write_u32(self.protocol_version);
            w.write_u64(self.request_id);
            w.write_u8(RESP_STATUS_OK_JSON);
            w.str(raw).map_err(|_| frame_len_err())
        }
    }

    fn decode_binary(bytes: &[u8]) -> BistreResult<Self> {
        decode_rpc_response_wire(bytes).map_err(|_| decode_err())
    }
}

/// Shrinks a reusable scratch buffer after a frame if it grew past [`MAX_RETAINED_SCRATCH_BYTES`].
pub fn reset_scratch_after_frame(buf: &mut Vec<u8>) {
    if buf.capacity() > MAX_RETAINED_SCRATCH_BYTES {
        *buf = Vec::new();
    } else {
        buf.clear();
    }
}

/// Releases excess capacity on an idle scratch buffer above [`IDLE_SCRATCH_SHRINK_BYTES`].
pub fn shrink_scratch_if_idle(buf: &mut Vec<u8>) {
    buf.clear();
    if buf.capacity() > IDLE_SCRATCH_SHRINK_BYTES {
        buf.shrink_to(IDLE_SCRATCH_SHRINK_BYTES);
    }
}
