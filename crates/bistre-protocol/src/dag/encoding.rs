//! Deterministic canonical encoding and BLAKE3 content addressing for [`DagNode`](super::DagNode).
//!
//! Serializes `NodePayload` directly in lexicographic key order without building intermediate
//! `serde_json::Value` DOM trees or `BTreeMap`s, eliminating 3x DOM canonicalization overhead.

use std::cell::RefCell;

use serde::ser::{SerializeMap, Serializer};
use serde_json::Serializer as JsonSerializer;

use crate::{BistreError, BistreResult, DiagnosticKey, NodeRole};

use super::{NodeId, NodeKind, NodePayload};

const DOMAIN_TAG: &[u8] = b"bistre.dag.node.v1\0";
const MAX_RETAINED_SCRATCH_CAP: usize = 64 * 1024;

thread_local! {
    static ENCODE_SCRATCH: RefCell<Vec<u8>> = RefCell::new(Vec::with_capacity(512));
}

fn encode_err<E>(_: E) -> BistreError {
    BistreError::with_detail(DiagnosticKey::InternalError, "dag_payload_encode")
}

#[inline]
const fn json_escape_mask_u64(w: u64) -> u64 {
    let has_ctrl = w.wrapping_sub(0x2020_2020_2020_2020) & !w & 0x8080_8080_8080_8080;
    let q = w ^ 0x2222_2222_2222_2222;
    let has_quote = q.wrapping_sub(0x0101_0101_0101_0101) & !q & 0x8080_8080_8080_8080;
    let s = w ^ 0x5c5c_5c5c_5c5c_5c5c;
    let has_backslash = s.wrapping_sub(0x0101_0101_0101_0101) & !s & 0x8080_8080_8080_8080;
    has_ctrl | has_quote | has_backslash
}

fn push_json_escape_byte(buf: &mut Vec<u8>, b: u8) {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    match b {
        b'"' => buf.extend_from_slice(br#"\""#),
        b'\\' => buf.extend_from_slice(br"\\"),
        b'\x08' => buf.extend_from_slice(br"\b"),
        b'\x0c' => buf.extend_from_slice(br"\f"),
        b'\n' => buf.extend_from_slice(br"\n"),
        b'\r' => buf.extend_from_slice(br"\r"),
        b'\t' => buf.extend_from_slice(br"\t"),
        other => {
            let hi = HEX.get(usize::from(other >> 4)).copied().unwrap_or(b'0');
            let lo = HEX.get(usize::from(other & 0x0f)).copied().unwrap_or(b'0');
            buf.extend_from_slice(&[b'\\', b'u', b'0', b'0', hi, lo]);
        }
    }
}

fn push_json_str(buf: &mut Vec<u8>, s: &str) {
    let bytes = s.as_bytes();
    buf.reserve(
        bytes
            .len()
            .saturating_add(bytes.len() / 16)
            .saturating_add(16),
    );
    buf.push(b'"');
    let mut start = 0_usize;
    let mut idx = 0_usize;
    while let Some(rem) = bytes.get(idx..) {
        let mut advanced = false;
        for chunk in rem.as_chunks::<8>().0 {
            let mask = json_escape_mask_u64(u64::from_le_bytes(*chunk));
            if mask == 0 {
                idx = idx.saturating_add(8);
                continue;
            }
            let hit = idx.saturating_add((mask.trailing_zeros() / 8) as usize);
            if hit > start
                && let Some(clean) = bytes.get(start..hit)
            {
                buf.extend_from_slice(clean);
            }
            if let Some(&b) = bytes.get(hit) {
                if b == b'\n' {
                    buf.extend_from_slice(br"\n");
                } else {
                    push_json_escape_byte(buf, b);
                }
            }
            idx = hit.saturating_add(1);
            start = idx;
            advanced = true;
            break;
        }
        if !advanced {
            break;
        }
    }
    while let Some(&b) = bytes.get(idx) {
        if b < 0x20 || b == b'"' || b == b'\\' {
            if idx > start
                && let Some(clean) = bytes.get(start..idx)
            {
                buf.extend_from_slice(clean);
            }
            if b == b'\n' {
                buf.extend_from_slice(br"\n");
            } else {
                push_json_escape_byte(buf, b);
            }
            start = idx.saturating_add(1);
        }
        idx = idx.saturating_add(1);
    }
    if let Some(tail) = bytes.get(start..) {
        buf.extend_from_slice(tail);
    }
    buf.push(b'"');
}

fn push_node_id_hex(buf: &mut Vec<u8>, id: &NodeId) {
    let hex = id.to_hex();
    buf.extend_from_slice(hex.as_bytes());
}

fn push_len_prefixed(buf: &mut Vec<u8>, bytes: &[u8]) {
    let len = u64::try_from(bytes.len()).unwrap_or(u64::MAX);
    buf.extend_from_slice(&len.to_le_bytes());
    buf.extend_from_slice(bytes);
}

fn push_u32_decimal(buf: &mut Vec<u8>, mut n: u32) {
    if n == 0 {
        buf.push(b'0');
        return;
    }
    let mut digits = [0_u8; 10];
    let mut idx = digits.len();
    while n > 0 {
        idx -= 1;
        let rem = u8::try_from(n % 10).unwrap_or(0);
        if let Some(slot) = digits.get_mut(idx) {
            *slot = b'0' + rem;
        }
        n /= 10;
    }
    if let Some(slice) = digits.get(idx..) {
        buf.extend_from_slice(slice);
    }
}

fn serialize_message_canonical(
    buf: &mut Vec<u8>,
    role: NodeRole,
    content: &str,
    provider_meta_json: Option<&str>,
    sub_run_id: Option<&str>,
    legacy_node_id: Option<&str>,
) {
    // Lexicographic order: content, kind, legacy_node_id, provider_meta_json, role, sub_run_id
    buf.extend_from_slice(br#"{"content":"#);
    push_json_str(buf, content);
    buf.extend_from_slice(br#","kind":"message""#);
    if let Some(v) = legacy_node_id {
        buf.extend_from_slice(br#","legacy_node_id":"#);
        push_json_str(buf, v);
    }
    if let Some(v) = provider_meta_json {
        buf.extend_from_slice(br#","provider_meta_json":"#);
        push_json_str(buf, v);
    }
    buf.extend_from_slice(br#","role":""#);
    buf.extend_from_slice(role.as_str().as_bytes());
    buf.push(b'"');
    if let Some(v) = sub_run_id {
        buf.extend_from_slice(br#","sub_run_id":"#);
        push_json_str(buf, v);
    }
    buf.push(b'}');
}

fn serialize_branch_fold_canonical(
    buf: &mut Vec<u8>,
    summary: &str,
    folded_branch_head: NodeId,
    folded_count: u32,
) {
    // Lexicographic order: folded_branch_head, folded_count, kind, summary
    buf.extend_from_slice(br#"{"folded_branch_head":""#);
    push_node_id_hex(buf, &folded_branch_head);
    buf.extend_from_slice(br#"","folded_count":"#);
    push_u32_decimal(buf, folded_count);
    buf.extend_from_slice(br#","kind":"branch_fold","summary":"#);
    push_json_str(buf, summary);
    buf.push(b'}');
}

fn hash_len_prefixed(hasher: &mut blake3::Hasher, bytes: &[u8]) {
    let len = u64::try_from(bytes.len()).unwrap_or(u64::MAX);
    hasher.update(&len.to_le_bytes());
    hasher.update(bytes);
}

fn serialize_canonical_payload_into(payload: &NodePayload, buf: &mut Vec<u8>) -> BistreResult<()> {
    match payload {
        NodePayload::Message {
            role,
            content,
            provider_meta_json,
            sub_run_id,
            legacy_node_id,
        } => {
            serialize_message_canonical(
                buf,
                *role,
                content,
                provider_meta_json.as_deref(),
                sub_run_id.as_deref(),
                legacy_node_id.as_deref(),
            );
            Ok(())
        }
        NodePayload::BranchFold {
            summary,
            folded_branch_head,
            folded_count,
        } => {
            serialize_branch_fold_canonical(buf, summary, *folded_branch_head, *folded_count);
            Ok(())
        }
        other => serialize_other_payload_canonical(other, buf),
    }
}

fn serialize_other_payload_canonical(payload: &NodePayload, buf: &mut Vec<u8>) -> BistreResult<()> {
    let mut ser = JsonSerializer::new(buf);
    let map_err = encode_err;
    match payload {
        NodePayload::Message { .. } | NodePayload::BranchFold { .. } => {}
        NodePayload::Plan {
            scope,
            title,
            status,
            body_json,
        } => {
            // Lexicographic order: body_json, kind, scope, status, title
            let mut map = ser.serialize_map(Some(5)).map_err(map_err)?;
            map.serialize_entry("body_json", body_json)
                .map_err(map_err)?;
            map.serialize_entry("kind", "plan").map_err(map_err)?;
            map.serialize_entry("scope", scope).map_err(map_err)?;
            map.serialize_entry("status", status).map_err(map_err)?;
            map.serialize_entry("title", title).map_err(map_err)?;
            map.end().map_err(map_err)?;
        }
        NodePayload::Diff {
            file_path,
            before_blake3,
            after_blake3,
            pre_image_hex,
            run_id,
            legacy_checkpoint_id,
        } => {
            // Lexicographic order: after_blake3, before_blake3, file_path, kind,
            // legacy_checkpoint_id, pre_image_hex, run_id
            let mut map = ser.serialize_map(None).map_err(map_err)?;
            map.serialize_entry("after_blake3", after_blake3)
                .map_err(map_err)?;
            map.serialize_entry("before_blake3", before_blake3)
                .map_err(map_err)?;
            map.serialize_entry("file_path", file_path)
                .map_err(map_err)?;
            map.serialize_entry("kind", "diff").map_err(map_err)?;
            if let Some(v) = legacy_checkpoint_id {
                map.serialize_entry("legacy_checkpoint_id", v)
                    .map_err(map_err)?;
            }
            map.serialize_entry("pre_image_hex", pre_image_hex)
                .map_err(map_err)?;
            if let Some(v) = run_id {
                map.serialize_entry("run_id", v).map_err(map_err)?;
            }
            map.end().map_err(map_err)?;
        }
        NodePayload::ToolCall {
            run_id,
            step_index,
            tool_name,
            risk_tier,
            idempotency_key,
            status,
            input_json,
            output_json,
            duration_ms,
            completed_at_ms,
            legacy_step_id,
        } => {
            // Lexicographic order: completed_at_ms, duration_ms, idempotency_key, input_json,
            // kind, legacy_step_id, output_json, risk_tier, run_id, status, step_index, tool_name
            let mut map = ser.serialize_map(None).map_err(map_err)?;
            if let Some(v) = completed_at_ms {
                map.serialize_entry("completed_at_ms", v).map_err(map_err)?;
            }
            map.serialize_entry("duration_ms", duration_ms)
                .map_err(map_err)?;
            map.serialize_entry("idempotency_key", idempotency_key)
                .map_err(map_err)?;
            map.serialize_entry("input_json", input_json)
                .map_err(map_err)?;
            map.serialize_entry("kind", "tool_call").map_err(map_err)?;
            if let Some(v) = legacy_step_id {
                map.serialize_entry("legacy_step_id", v).map_err(map_err)?;
            }
            map.serialize_entry("output_json", output_json)
                .map_err(map_err)?;
            map.serialize_entry("risk_tier", risk_tier)
                .map_err(map_err)?;
            map.serialize_entry("run_id", run_id).map_err(map_err)?;
            map.serialize_entry("status", status).map_err(map_err)?;
            map.serialize_entry("step_index", step_index)
                .map_err(map_err)?;
            map.serialize_entry("tool_name", tool_name)
                .map_err(map_err)?;
            map.end().map_err(map_err)?;
        }
        NodePayload::Artifact {
            artifact_kind,
            filename,
            mime_type,
            byte_len,
            sha256,
            storage_rel_path,
            extracted_text,
            legacy_attachment_id,
        } => {
            // Lexicographic order: artifact_kind, byte_len, extracted_text, filename, kind,
            // legacy_attachment_id, mime_type, sha256, storage_rel_path
            let mut map = ser.serialize_map(None).map_err(map_err)?;
            map.serialize_entry("artifact_kind", artifact_kind)
                .map_err(map_err)?;
            map.serialize_entry("byte_len", byte_len).map_err(map_err)?;
            map.serialize_entry("extracted_text", extracted_text)
                .map_err(map_err)?;
            map.serialize_entry("filename", filename).map_err(map_err)?;
            map.serialize_entry("kind", "artifact").map_err(map_err)?;
            if let Some(v) = legacy_attachment_id {
                map.serialize_entry("legacy_attachment_id", v)
                    .map_err(map_err)?;
            }
            map.serialize_entry("mime_type", mime_type)
                .map_err(map_err)?;
            map.serialize_entry("sha256", sha256).map_err(map_err)?;
            map.serialize_entry("storage_rel_path", storage_rel_path)
                .map_err(map_err)?;
            map.end().map_err(map_err)?;
        }
        NodePayload::SessionMeta { key, value } => {
            // Lexicographic order: key, kind, value
            let mut map = ser.serialize_map(Some(3)).map_err(map_err)?;
            map.serialize_entry("key", key).map_err(map_err)?;
            map.serialize_entry("kind", "session_meta")
                .map_err(map_err)?;
            map.serialize_entry("value", value).map_err(map_err)?;
            map.end().map_err(map_err)?;
        }
    }
    Ok(())
}

fn serialize_canonical_payload(payload: &NodePayload) -> BistreResult<Vec<u8>> {
    let mut buf = Vec::with_capacity(256);
    serialize_canonical_payload_into(payload, &mut buf)?;
    Ok(buf)
}

/// Encodes `payload` into a deterministic canonical JSON string with sorted keys.
pub fn encode_canonical_payload(payload: &NodePayload) -> BistreResult<String> {
    let bytes = serialize_canonical_payload(payload)?;
    String::from_utf8(bytes)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "dag_payload_utf8"))
}

fn hash_node_id(
    thread_id: &str,
    kind: NodeKind,
    parents: &[NodeId],
    canonical_payload: &[u8],
) -> NodeId {
    let mut hasher = blake3::Hasher::new();
    hasher.update(DOMAIN_TAG);
    hash_len_prefixed(&mut hasher, thread_id.as_bytes());
    hash_len_prefixed(&mut hasher, kind.as_str().as_bytes());
    let parent_count = u64::try_from(parents.len()).unwrap_or(u64::MAX);
    hasher.update(&parent_count.to_le_bytes());
    for parent in parents {
        let hex = parent.to_hex();
        hash_len_prefixed(&mut hasher, hex.as_bytes());
    }
    hash_len_prefixed(&mut hasher, canonical_payload);
    NodeId::from_hash(hasher.finalize())
}

/// Computes both the deterministic thread-scoped content-addressed [`NodeId`] and its canonical
/// JSON payload in a single zero-DOM serialization pass.
pub fn compute_node_id_and_json(
    thread_id: &str,
    kind: NodeKind,
    parents: &[NodeId],
    payload: &NodePayload,
) -> BistreResult<(NodeId, String)> {
    let bytes = serialize_canonical_payload(payload)?;
    let id = hash_node_id(thread_id, kind, parents, &bytes);
    let json = String::from_utf8(bytes)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "dag_payload_utf8"))?;
    Ok((id, json))
}

fn compute_node_id_into_buf(
    buf: &mut Vec<u8>,
    thread_id: &str,
    kind: NodeKind,
    parents: &[NodeId],
    payload: &NodePayload,
) -> BistreResult<NodeId> {
    buf.clear();
    buf.extend_from_slice(DOMAIN_TAG);
    push_len_prefixed(buf, thread_id.as_bytes());
    push_len_prefixed(buf, kind.as_str().as_bytes());
    let parent_count = u64::try_from(parents.len()).unwrap_or(u64::MAX);
    buf.extend_from_slice(&parent_count.to_le_bytes());
    for parent in parents {
        buf.extend_from_slice(&64_u64.to_le_bytes());
        push_node_id_hex(buf, parent);
    }
    let len_pos = buf.len();
    buf.extend_from_slice(&[0_u8; 8]);
    let payload_start = buf.len();
    serialize_canonical_payload_into(payload, buf)?;
    let payload_len = u64::try_from(buf.len().saturating_sub(payload_start)).unwrap_or(u64::MAX);
    if let Some(len_slot) = buf.get_mut(len_pos..payload_start) {
        len_slot.copy_from_slice(&payload_len.to_le_bytes());
    }
    Ok(NodeId::from_hash(blake3::hash(buf)))
}

pub(super) fn with_encode_scratch<R>(f: impl FnOnce(&mut Vec<u8>) -> R) -> R {
    ENCODE_SCRATCH.with(|cell| {
        if let Ok(mut buf) = cell.try_borrow_mut() {
            let res = f(&mut buf);
            if buf.capacity() > MAX_RETAINED_SCRATCH_CAP {
                buf.clear();
                buf.shrink_to(512);
            }
            res
        } else {
            let mut buf = Vec::with_capacity(512);
            f(&mut buf)
        }
    })
}

pub(super) fn write_thread_prefix(buf: &mut Vec<u8>, thread_id: &str) -> usize {
    buf.clear();
    buf.extend_from_slice(DOMAIN_TAG);
    push_len_prefixed(buf, thread_id.as_bytes());
    buf.len()
}

pub(super) fn compute_single_parent_node_id_with_prefix(
    buf: &mut Vec<u8>,
    prefix_len: usize,
    kind: NodeKind,
    parent: &NodeId,
    payload: &NodePayload,
) -> BistreResult<NodeId> {
    buf.truncate(prefix_len);
    push_len_prefixed(buf, kind.as_str().as_bytes());
    buf.extend_from_slice(&1_u64.to_le_bytes());
    buf.extend_from_slice(&64_u64.to_le_bytes());
    push_node_id_hex(buf, parent);
    let len_pos = buf.len();
    buf.extend_from_slice(&[0_u8; 8]);
    let payload_start = buf.len();
    serialize_canonical_payload_into(payload, buf)?;
    let payload_len = u64::try_from(buf.len().saturating_sub(payload_start)).unwrap_or(u64::MAX);
    if let Some(len_slot) = buf.get_mut(len_pos..payload_start) {
        len_slot.copy_from_slice(&payload_len.to_le_bytes());
    }
    Ok(NodeId::from_hash(blake3::hash(buf)))
}

/// Computes the deterministic thread-scoped content-addressed [`NodeId`] over
/// `(thread_id, kind, parents, payload)`.
///
/// Identical `(thread_id, kind, parents, payload)` inputs always produce the exact same
/// [`NodeId`], while any change to thread, kind, parent list, parent order, or payload changes
/// the digest.
pub fn compute_node_id(
    thread_id: &str,
    kind: NodeKind,
    parents: &[NodeId],
    payload: &NodePayload,
) -> BistreResult<NodeId> {
    with_encode_scratch(|buf| compute_node_id_into_buf(buf, thread_id, kind, parents, payload))
}

/// Encodes raw bytes as lowercase hex without extra crate dependencies.
#[must_use]
pub fn encode_hex_bytes(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(bytes.len().saturating_mul(2));
    for &byte in bytes {
        let hi = usize::from(byte >> 4);
        let lo = usize::from(byte & 0x0f);
        if let (Some(&h), Some(&l)) = (HEX.get(hi), HEX.get(lo)) {
            out.push(char::from(h));
            out.push(char::from(l));
        }
    }
    out
}

fn hex_nibble(byte: u8) -> Option<u8> {
    match byte {
        b'0'..=b'9' => Some(byte - b'0'),
        b'a'..=b'f' => Some(byte - b'a' + 10),
        b'A'..=b'F' => Some(byte - b'A' + 10),
        _ => None,
    }
}

/// Decodes a hex string back into raw bytes, failing closed on odd length or invalid digits.
pub fn decode_hex_bytes(hex: &str) -> BistreResult<Vec<u8>> {
    let raw = hex.as_bytes();
    if !raw.len().is_multiple_of(2) {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "invalid_hex_length",
        ));
    }
    let mut out = Vec::with_capacity(raw.len() / 2);
    for &[hi_b, lo_b] in raw.as_chunks::<2>().0 {
        let (Some(hi), Some(lo)) = (hex_nibble(hi_b), hex_nibble(lo_b)) else {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "invalid_hex_digit",
            ));
        };
        out.push((hi << 4) | lo);
    }
    Ok(out)
}
