//! Compact, safe binary wire codec for local daemon IPC frames.
//!
//! Replaces JSON-over-IPC envelopes on all RPC and event-stream connections with explicit
//! 1-byte opcodes, fixed-width little-endian scalars, and length-prefixed UTF-8/byte slices.

mod events;
mod history;
mod snapshot_fields;
#[cfg(test)]
mod snapshot_tests;
mod snapshots;
#[cfg(test)]
mod tests;

use serde::Deserialize;

use crate::{BistreError, BistreResult, DaemonRpcRequest, DaemonRpcResponse, DiagnosticKey};

pub use events::RawDaemonEventFrame;
pub use history::{
    ProjectedNodeAttachment, ProjectedNodeRecord, decode_node_records, decode_projected_nodes,
    decode_thread_summaries, decode_tree_outline, encode_node_records, encode_projected_nodes,
    encode_thread_summaries, encode_tree_outline,
};
pub(crate) use history::{read_projected_nodes, write_projected_nodes};
pub use snapshot_fields::ProjectedProviderProfile;
pub use snapshots::{
    ProjectedBootSnapshot, ProjectedThreadSnapshot, SNAPSHOT_BIN_VERSION, decode_boot_snapshot_ui,
    decode_thread_snapshot_ui, encode_boot_snapshot_ui, encode_thread_snapshot_ui,
};

/// Maximum logical element count accepted for any binary array field to fail closed on corrupt frames.
pub(crate) const MAX_BINARY_ARRAY_ITEMS: usize = 1_000_000;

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
            _ => None,
        }
    }
}

/// Binary response status discriminator inside `FrameKind::RpcResponse`.
const RESP_STATUS_OK_JSON: u8 = 0;
const RESP_STATUS_ERR: u8 = 1;
const RESP_STATUS_OK_NODES: u8 = 2;
const RESP_STATUS_OK_THREADS: u8 = 3;
const RESP_STATUS_OK_TREE_OUTLINE: u8 = 4;
const RESP_STATUS_OK_RENDER_PROJECTION: u8 = 5;
const RESP_STATUS_OK_SETTINGS_PROJECTION: u8 = 6;
const RESP_STATUS_OK_SETTING_MUTATION_RESULT: u8 = 7;
const RESP_STATUS_OK_BOOT_SNAPSHOT: u8 = 8;
const RESP_STATUS_OK_THREAD_SNAPSHOT: u8 = 9;
const RESP_STATUS_OK_UNFOLD_BRANCH: u8 = 10;

/// Typed compact binary payload carried directly inside [`DaemonRpcResponse`] for hot history,
/// snapshot, and projection reads.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum BinaryRpcPayload {
    ProjectedNodesBytes(Vec<u8>),
    ThreadsBytes(Vec<u8>),
    TreeOutlineBytes(Vec<u8>),
    RenderProjectionBytes(Vec<u8>),
    SettingsProjectionBytes(Vec<u8>),
    SettingMutationResultBytes(Vec<u8>),
    BootSnapshotBytes(Vec<u8>),
    ThreadSnapshotBytes(Vec<u8>),
    UnfoldBranchBytes(Vec<u8>),
}

impl BinaryRpcPayload {
    /// Serializes this binary payload to JSON when a raw-JSON boundary requires JSON output.
    pub fn to_json_string(&self) -> BistreResult<String> {
        let encoded = match self {
            Self::ProjectedNodesBytes(bytes) => {
                let nodes = decode_projected_nodes(bytes)?;
                serde_json::to_string(&nodes)
            }
            Self::ThreadsBytes(bytes) => {
                let threads = decode_thread_summaries(bytes)?;
                serde_json::to_string(&threads)
            }
            Self::TreeOutlineBytes(bytes) => {
                let outline = decode_tree_outline(bytes)?;
                serde_json::to_string(&outline)
            }
            Self::RenderProjectionBytes(bytes) => {
                let proj = crate::decode_render_projection(bytes)?;
                serde_json::to_string(&proj)
            }
            Self::SettingsProjectionBytes(bytes) => {
                let proj = crate::decode_settings_projection(bytes)?;
                serde_json::to_string(&proj)
            }
            Self::SettingMutationResultBytes(bytes) => {
                let res = crate::decode_setting_mutation_result(bytes)?;
                serde_json::to_string(&res)
            }
            Self::BootSnapshotBytes(bytes) => {
                let snap = decode_boot_snapshot_ui(bytes)?;
                serde_json::to_string(&snap)
            }
            Self::ThreadSnapshotBytes(bytes) => {
                let snap = decode_thread_snapshot_ui(bytes)?;
                serde_json::to_string(&snap)
            }
            Self::UnfoldBranchBytes(bytes) => {
                let res = crate::decode_unfold_branch_response(bytes)?;
                serde_json::to_string(&res)
            }
        };
        encoded.map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "ipc_encode"))
    }
}

/// Wire codec trait implemented by all local IPC frame types (`DaemonRpcRequest`,
/// `DaemonRpcResponse`, `DaemonEventFrame`).
pub trait BinaryIpcFrame: Sized {
    /// Appends the compact binary representation of `self` to `out`.
    fn encode_binary(&self, out: &mut Vec<u8>) -> BistreResult<()>;

    /// Decodes `self` from a complete, validated frame byte slice.
    fn decode_binary(bytes: &[u8]) -> BistreResult<Self>;
}

/// Safe, bounds-checked little-endian binary writer appending into a reusable `Vec<u8>`.
#[derive(Debug)]
pub struct BinWriter<'a> {
    buf: &'a mut Vec<u8>,
}

impl<'a> BinWriter<'a> {
    pub const fn new(buf: &'a mut Vec<u8>) -> Self {
        Self { buf }
    }

    pub fn write_u8(&mut self, v: u8) {
        self.buf.push(v);
    }

    pub fn write_bool(&mut self, v: bool) {
        self.buf.push(u8::from(v));
    }

    pub fn write_u32(&mut self, v: u32) {
        self.buf.extend_from_slice(&v.to_le_bytes());
    }

    pub fn write_i32(&mut self, v: i32) {
        self.buf.extend_from_slice(&v.to_le_bytes());
    }

    pub fn write_u64(&mut self, v: u64) {
        self.buf.extend_from_slice(&v.to_le_bytes());
    }

    pub fn write_i64(&mut self, v: i64) {
        self.buf.extend_from_slice(&v.to_le_bytes());
    }

    pub fn write_bytes(&mut self, bytes: &[u8]) -> BistreResult<()> {
        let len = u32::try_from(bytes.len())
            .map_err(|_| BistreError::with_detail(DiagnosticKey::InvalidInput, "ipc_frame_len"))?;
        self.write_u32(len);
        self.buf.extend_from_slice(bytes);
        Ok(())
    }

    pub fn write_str(&mut self, s: &str) -> BistreResult<()> {
        self.write_bytes(s.as_bytes())
    }

    pub fn write_opt_str(&mut self, opt: Option<&str>) -> BistreResult<()> {
        if let Some(s) = opt {
            self.write_u8(1);
            self.write_str(s)
        } else {
            self.write_u8(0);
            Ok(())
        }
    }

    pub fn write_opt_u32(&mut self, opt: Option<u32>) {
        match opt {
            Some(v) => {
                self.write_u8(1);
                self.write_u32(v);
            }
            None => self.write_u8(0),
        }
    }

    pub fn write_opt_u64(&mut self, opt: Option<u64>) {
        match opt {
            Some(v) => {
                self.write_u8(1);
                self.write_u64(v);
            }
            None => self.write_u8(0),
        }
    }
}

/// Safe, zero-copy little-endian binary reader advancing across a borrowed `&[u8]` slice.
#[derive(Debug)]
pub(crate) struct BinReader<'a> {
    rem: &'a [u8],
}

impl<'a> BinReader<'a> {
    pub(crate) const fn new(bytes: &'a [u8]) -> Self {
        Self { rem: bytes }
    }

    pub(crate) fn finish(self) -> BistreResult<()> {
        if self.rem.is_empty() {
            Ok(())
        } else {
            Err(decode_err())
        }
    }

    fn take(&mut self, n: usize) -> BistreResult<&'a [u8]> {
        let Some((head, tail)) = self.rem.split_at_checked(n) else {
            return Err(decode_err());
        };
        self.rem = tail;
        Ok(head)
    }

    pub(crate) fn read_u8(&mut self) -> BistreResult<u8> {
        let bytes = self.take(1)?;
        bytes.first().copied().ok_or_else(decode_err)
    }

    pub(crate) fn read_bool(&mut self) -> BistreResult<bool> {
        match self.read_u8()? {
            0 => Ok(false),
            1 => Ok(true),
            _ => Err(decode_err()),
        }
    }

    pub(crate) fn read_u32(&mut self) -> BistreResult<u32> {
        let raw: [u8; 4] = self.take(4)?.try_into().map_err(|_| decode_err())?;
        Ok(u32::from_le_bytes(raw))
    }

    pub(crate) fn read_i32(&mut self) -> BistreResult<i32> {
        let raw: [u8; 4] = self.take(4)?.try_into().map_err(|_| decode_err())?;
        Ok(i32::from_le_bytes(raw))
    }

    pub(crate) fn read_u64(&mut self) -> BistreResult<u64> {
        let raw: [u8; 8] = self.take(8)?.try_into().map_err(|_| decode_err())?;
        Ok(u64::from_le_bytes(raw))
    }

    pub(crate) fn read_i64(&mut self) -> BistreResult<i64> {
        let raw: [u8; 8] = self.take(8)?.try_into().map_err(|_| decode_err())?;
        Ok(i64::from_le_bytes(raw))
    }

    pub(crate) fn read_bytes(&mut self) -> BistreResult<&'a [u8]> {
        let len = usize::try_from(self.read_u32()?).map_err(|_| decode_err())?;
        self.take(len)
    }

    pub(crate) fn read_str(&mut self) -> BistreResult<&'a str> {
        let bytes = self.read_bytes()?;
        std::str::from_utf8(bytes).map_err(|_| decode_err())
    }

    pub(crate) fn read_string(&mut self) -> BistreResult<String> {
        self.read_str().map(str::to_owned)
    }

    pub(crate) fn read_opt_string(&mut self) -> BistreResult<Option<String>> {
        match self.read_u8()? {
            0 => Ok(None),
            1 => self.read_string().map(Some),
            _ => Err(decode_err()),
        }
    }

    pub(crate) fn read_opt_u32(&mut self) -> BistreResult<Option<u32>> {
        match self.read_u8()? {
            0 => Ok(None),
            1 => self.read_u32().map(Some),
            _ => Err(decode_err()),
        }
    }

    pub(crate) fn read_count(&mut self) -> BistreResult<usize> {
        let count = usize::try_from(self.read_u32()?).map_err(|_| decode_err())?;
        if count > MAX_BINARY_ARRAY_ITEMS {
            return Err(decode_err());
        }
        Ok(count)
    }
}

pub(crate) fn decode_err() -> BistreError {
    BistreError::with_detail(DiagnosticKey::InternalError, "ipc_decode")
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

impl BinaryIpcFrame for DaemonRpcRequest {
    fn encode_binary(&self, out: &mut Vec<u8>) -> BistreResult<()> {
        encode_rpc_request_parts(
            out,
            self.protocol_version,
            self.request_id,
            &self.method,
            self.params.get(),
        )
    }

    fn decode_binary(bytes: &[u8]) -> BistreResult<Self> {
        let mut r = BinReader::new(bytes);
        if r.read_u8()? != FrameKind::RpcRequest as u8 {
            return Err(decode_err());
        }
        let protocol_version = r.read_u32()?;
        let request_id = r.read_u64()?;
        let method = r.read_string()?;
        let params_str = r.read_string()?;
        r.finish()?;
        let params =
            serde_json::value::RawValue::from_string(params_str).map_err(|_| decode_err())?;
        Ok(Self {
            protocol_version,
            request_id,
            method,
            params,
        })
    }
}

impl BinaryIpcFrame for DaemonRpcResponse {
    fn encode_binary(&self, out: &mut Vec<u8>) -> BistreResult<()> {
        let mut w = BinWriter::new(out);
        w.write_u8(FrameKind::RpcResponse as u8);
        w.write_u32(self.protocol_version);
        w.write_u64(self.request_id);
        if let Some(err) = &self.error {
            w.write_u8(RESP_STATUS_ERR);
            w.write_str(err.key.as_key())?;
            return w.write_opt_str(err.detail_code.as_deref());
        }
        match &self.binary_payload {
            Some(BinaryRpcPayload::ProjectedNodesBytes(bytes)) => {
                w.write_u8(RESP_STATUS_OK_NODES);
                w.write_bytes(bytes)
            }
            Some(BinaryRpcPayload::ThreadsBytes(bytes)) => {
                w.write_u8(RESP_STATUS_OK_THREADS);
                w.write_bytes(bytes)
            }
            Some(BinaryRpcPayload::TreeOutlineBytes(bytes)) => {
                w.write_u8(RESP_STATUS_OK_TREE_OUTLINE);
                w.write_bytes(bytes)
            }
            Some(BinaryRpcPayload::RenderProjectionBytes(bytes)) => {
                w.write_u8(RESP_STATUS_OK_RENDER_PROJECTION);
                w.write_bytes(bytes)
            }
            Some(BinaryRpcPayload::SettingsProjectionBytes(bytes)) => {
                w.write_u8(RESP_STATUS_OK_SETTINGS_PROJECTION);
                w.write_bytes(bytes)
            }
            Some(BinaryRpcPayload::SettingMutationResultBytes(bytes)) => {
                w.write_u8(RESP_STATUS_OK_SETTING_MUTATION_RESULT);
                w.write_bytes(bytes)
            }
            Some(BinaryRpcPayload::BootSnapshotBytes(bytes)) => {
                w.write_u8(RESP_STATUS_OK_BOOT_SNAPSHOT);
                w.write_bytes(bytes)
            }
            Some(BinaryRpcPayload::ThreadSnapshotBytes(bytes)) => {
                w.write_u8(RESP_STATUS_OK_THREAD_SNAPSHOT);
                w.write_bytes(bytes)
            }
            Some(BinaryRpcPayload::UnfoldBranchBytes(bytes)) => {
                w.write_u8(RESP_STATUS_OK_UNFOLD_BRANCH);
                w.write_bytes(bytes)
            }
            None => {
                w.write_u8(RESP_STATUS_OK_JSON);
                w.write_str(self.payload.get())
            }
        }
    }

    fn decode_binary(bytes: &[u8]) -> BistreResult<Self> {
        let mut r = BinReader::new(bytes);
        if r.read_u8()? != FrameKind::RpcResponse as u8 {
            return Err(decode_err());
        }
        let protocol_version = r.read_u32()?;
        let request_id = r.read_u64()?;
        let status = r.read_u8()?;
        let mk_bin = |payload| Self {
            protocol_version,
            request_id,
            payload: Box::default(),
            error: None,
            binary_payload: Some(payload),
        };
        let resp = match status {
            RESP_STATUS_OK_JSON => {
                let raw = r.read_string()?;
                let payload =
                    serde_json::value::RawValue::from_string(raw).map_err(|_| decode_err())?;
                Self {
                    protocol_version,
                    request_id,
                    payload,
                    error: None,
                    binary_payload: None,
                }
            }
            RESP_STATUS_ERR => {
                let key = parse_diagnostic_key(r.read_str()?);
                let detail_code = r.read_opt_string()?;
                Self {
                    protocol_version,
                    request_id,
                    payload: Box::default(),
                    error: Some(BistreError { key, detail_code }),
                    binary_payload: None,
                }
            }
            RESP_STATUS_OK_NODES => mk_bin(BinaryRpcPayload::ProjectedNodesBytes(
                r.read_bytes()?.to_vec(),
            )),
            RESP_STATUS_OK_THREADS => {
                mk_bin(BinaryRpcPayload::ThreadsBytes(r.read_bytes()?.to_vec()))
            }
            RESP_STATUS_OK_TREE_OUTLINE => {
                mk_bin(BinaryRpcPayload::TreeOutlineBytes(r.read_bytes()?.to_vec()))
            }
            RESP_STATUS_OK_RENDER_PROJECTION => mk_bin(BinaryRpcPayload::RenderProjectionBytes(
                r.read_bytes()?.to_vec(),
            )),
            RESP_STATUS_OK_SETTINGS_PROJECTION => mk_bin(
                BinaryRpcPayload::SettingsProjectionBytes(r.read_bytes()?.to_vec()),
            ),
            RESP_STATUS_OK_SETTING_MUTATION_RESULT => mk_bin(
                BinaryRpcPayload::SettingMutationResultBytes(r.read_bytes()?.to_vec()),
            ),
            RESP_STATUS_OK_BOOT_SNAPSHOT => mk_bin(BinaryRpcPayload::BootSnapshotBytes(
                r.read_bytes()?.to_vec(),
            )),
            RESP_STATUS_OK_THREAD_SNAPSHOT => mk_bin(BinaryRpcPayload::ThreadSnapshotBytes(
                r.read_bytes()?.to_vec(),
            )),
            RESP_STATUS_OK_UNFOLD_BRANCH => mk_bin(BinaryRpcPayload::UnfoldBranchBytes(
                r.read_bytes()?.to_vec(),
            )),
            _ => return Err(decode_err()),
        };
        r.finish()?;
        Ok(resp)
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
