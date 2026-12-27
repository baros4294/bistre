//! Canonical lexicographic JSON serialization for [`NodePayload`] without intermediate DOM trees.

use serde::ser::{SerializeMap, Serializer};
use serde_json::Serializer as JsonSerializer;

use crate::{BistreError, BistreResult, DiagnosticKey, NodeRole};

use super::super::{NodeId, NodePayload};
use super::push_node_id_hex;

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

#[inline]
pub(in super::super) fn is_clean_json_ascii(bytes: &[u8]) -> bool {
    let (chunks, tail) = bytes.as_chunks::<8>();
    let mut dirty = 0_u64;
    for chunk in chunks {
        let w = u64::from_le_bytes(*chunk);
        dirty |= (w & 0x8080_8080_8080_8080) | json_escape_mask_u64(w);
    }
    if dirty != 0 {
        return false;
    }
    for &b in tail {
        if !(0x20..0x80).contains(&b) || b == b'"' || b == b'\\' {
            return false;
        }
    }
    true
}

pub(in super::super) fn push_json_str_content(buf: &mut Vec<u8>, s: &str) {
    let bytes = s.as_bytes();
    buf.reserve(
        bytes
            .len()
            .saturating_add(bytes.len() / 16)
            .saturating_add(16),
    );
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
}

fn push_json_str(buf: &mut Vec<u8>, s: &str) {
    buf.push(b'"');
    push_json_str_content(buf, s);
    buf.push(b'"');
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

pub(in super::super) fn write_branch_fold_json_prefix(
    buf: &mut Vec<u8>,
    folded_branch_head: NodeId,
    folded_count: u32,
) {
    // Lexicographic order: folded_branch_head, folded_count, kind, summary
    buf.extend_from_slice(br#"{"folded_branch_head":""#);
    push_node_id_hex(buf, &folded_branch_head);
    buf.extend_from_slice(br#"","folded_count":"#);
    push_u32_decimal(buf, folded_count);
    buf.extend_from_slice(br#","kind":"branch_fold","summary":""#);
}

fn serialize_branch_fold_canonical(
    buf: &mut Vec<u8>,
    summary: &str,
    folded_branch_head: NodeId,
    folded_count: u32,
) {
    write_branch_fold_json_prefix(buf, folded_branch_head, folded_count);
    push_json_str_content(buf, summary);
    buf.extend_from_slice(br#""}"#);
}

fn serialize_plan_canonical(
    ser: &mut JsonSerializer<&mut Vec<u8>>,
    payload: &NodePayload,
) -> BistreResult<()> {
    let NodePayload::Plan {
        scope,
        title,
        status,
        body_json,
    } = payload
    else {
        return Ok(());
    };
    // Lexicographic order: body_json, kind, scope, status, title
    let mut map = ser.serialize_map(Some(5)).map_err(encode_err)?;
    map.serialize_entry("body_json", body_json)
        .map_err(encode_err)?;
    map.serialize_entry("kind", "plan").map_err(encode_err)?;
    map.serialize_entry("scope", scope).map_err(encode_err)?;
    map.serialize_entry("status", status).map_err(encode_err)?;
    map.serialize_entry("title", title).map_err(encode_err)?;
    map.end().map_err(encode_err)
}

fn serialize_diff_canonical(
    ser: &mut JsonSerializer<&mut Vec<u8>>,
    payload: &NodePayload,
) -> BistreResult<()> {
    let NodePayload::Diff {
        file_path,
        before_blake3,
        after_blake3,
        pre_image_hex,
        run_id,
        legacy_checkpoint_id,
    } = payload
    else {
        return Ok(());
    };
    // Lexicographic order: after_blake3, before_blake3, file_path, kind,
    // legacy_checkpoint_id, pre_image_hex, run_id
    let mut map = ser.serialize_map(None).map_err(encode_err)?;
    map.serialize_entry("after_blake3", after_blake3)
        .map_err(encode_err)?;
    map.serialize_entry("before_blake3", before_blake3)
        .map_err(encode_err)?;
    map.serialize_entry("file_path", file_path)
        .map_err(encode_err)?;
    map.serialize_entry("kind", "diff").map_err(encode_err)?;
    if let Some(v) = legacy_checkpoint_id {
        map.serialize_entry("legacy_checkpoint_id", v)
            .map_err(encode_err)?;
    }
    map.serialize_entry("pre_image_hex", pre_image_hex)
        .map_err(encode_err)?;
    if let Some(v) = run_id {
        map.serialize_entry("run_id", v).map_err(encode_err)?;
    }
    map.end().map_err(encode_err)
}

fn serialize_tool_call_canonical(
    ser: &mut JsonSerializer<&mut Vec<u8>>,
    payload: &NodePayload,
) -> BistreResult<()> {
    let NodePayload::ToolCall {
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
    } = payload
    else {
        return Ok(());
    };
    // Lexicographic order: completed_at_ms, duration_ms, idempotency_key, input_json,
    // kind, legacy_step_id, output_json, risk_tier, run_id, status, step_index, tool_name
    let mut map = ser.serialize_map(None).map_err(encode_err)?;
    if let Some(v) = completed_at_ms {
        map.serialize_entry("completed_at_ms", v)
            .map_err(encode_err)?;
    }
    map.serialize_entry("duration_ms", duration_ms)
        .map_err(encode_err)?;
    map.serialize_entry("idempotency_key", idempotency_key)
        .map_err(encode_err)?;
    map.serialize_entry("input_json", input_json)
        .map_err(encode_err)?;
    map.serialize_entry("kind", "tool_call")
        .map_err(encode_err)?;
    if let Some(v) = legacy_step_id {
        map.serialize_entry("legacy_step_id", v)
            .map_err(encode_err)?;
    }
    map.serialize_entry("output_json", output_json)
        .map_err(encode_err)?;
    map.serialize_entry("risk_tier", risk_tier)
        .map_err(encode_err)?;
    map.serialize_entry("run_id", run_id).map_err(encode_err)?;
    map.serialize_entry("status", status).map_err(encode_err)?;
    map.serialize_entry("step_index", step_index)
        .map_err(encode_err)?;
    map.serialize_entry("tool_name", tool_name)
        .map_err(encode_err)?;
    map.end().map_err(encode_err)
}

fn serialize_artifact_canonical(
    ser: &mut JsonSerializer<&mut Vec<u8>>,
    payload: &NodePayload,
) -> BistreResult<()> {
    let NodePayload::Artifact {
        artifact_kind,
        filename,
        mime_type,
        byte_len,
        sha256,
        storage_rel_path,
        extracted_text,
        legacy_attachment_id,
    } = payload
    else {
        return Ok(());
    };
    // Lexicographic order: artifact_kind, byte_len, extracted_text, filename, kind,
    // legacy_attachment_id, mime_type, sha256, storage_rel_path
    let mut map = ser.serialize_map(None).map_err(encode_err)?;
    map.serialize_entry("artifact_kind", artifact_kind)
        .map_err(encode_err)?;
    map.serialize_entry("byte_len", byte_len)
        .map_err(encode_err)?;
    map.serialize_entry("extracted_text", extracted_text)
        .map_err(encode_err)?;
    map.serialize_entry("filename", filename)
        .map_err(encode_err)?;
    map.serialize_entry("kind", "artifact")
        .map_err(encode_err)?;
    if let Some(v) = legacy_attachment_id {
        map.serialize_entry("legacy_attachment_id", v)
            .map_err(encode_err)?;
    }
    map.serialize_entry("mime_type", mime_type)
        .map_err(encode_err)?;
    map.serialize_entry("sha256", sha256).map_err(encode_err)?;
    map.serialize_entry("storage_rel_path", storage_rel_path)
        .map_err(encode_err)?;
    map.end().map_err(encode_err)
}

fn serialize_session_meta_canonical(
    ser: &mut JsonSerializer<&mut Vec<u8>>,
    payload: &NodePayload,
) -> BistreResult<()> {
    let NodePayload::SessionMeta { key, value } = payload else {
        return Ok(());
    };
    // Lexicographic order: key, kind, value
    let mut map = ser.serialize_map(Some(3)).map_err(encode_err)?;
    map.serialize_entry("key", key).map_err(encode_err)?;
    map.serialize_entry("kind", "session_meta")
        .map_err(encode_err)?;
    map.serialize_entry("value", value).map_err(encode_err)?;
    map.end().map_err(encode_err)
}

fn serialize_other_payload_canonical(payload: &NodePayload, buf: &mut Vec<u8>) -> BistreResult<()> {
    let mut ser = JsonSerializer::new(buf);
    match payload {
        NodePayload::Message { .. } | NodePayload::BranchFold { .. } => Ok(()),
        NodePayload::Plan { .. } => serialize_plan_canonical(&mut ser, payload),
        NodePayload::Diff { .. } => serialize_diff_canonical(&mut ser, payload),
        NodePayload::ToolCall { .. } => serialize_tool_call_canonical(&mut ser, payload),
        NodePayload::Artifact { .. } => serialize_artifact_canonical(&mut ser, payload),
        NodePayload::SessionMeta { .. } => serialize_session_meta_canonical(&mut ser, payload),
    }
}

pub(super) fn serialize_canonical_payload_into(
    payload: &NodePayload,
    buf: &mut Vec<u8>,
) -> BistreResult<()> {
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

pub(super) fn serialize_canonical_payload(payload: &NodePayload) -> BistreResult<Vec<u8>> {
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
