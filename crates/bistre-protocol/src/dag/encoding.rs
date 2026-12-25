//! Deterministic canonical encoding and BLAKE3 content addressing for [`DagNode`](super::DagNode).

use std::collections::BTreeMap;

use serde_json::Value;

use crate::{BistreError, BistreResult, DiagnosticKey};

use super::{NodeId, NodeKind, NodePayload};

const DOMAIN_TAG: &[u8] = b"bistre.dag.node.v1\0";

fn hash_len_prefixed(hasher: &mut blake3::Hasher, bytes: &[u8]) {
    let len = u64::try_from(bytes.len()).unwrap_or(u64::MAX);
    hasher.update(&len.to_le_bytes());
    hasher.update(bytes);
}

/// Recursively canonicalizes a JSON value by sorting all object keys lexicographically.
#[must_use]
pub fn canonicalize_json_value(value: Value) -> Value {
    match value {
        Value::Object(map) => {
            let sorted: BTreeMap<String, Value> = map
                .into_iter()
                .map(|(k, v)| (k, canonicalize_json_value(v)))
                .collect();
            let mut out = serde_json::Map::with_capacity(sorted.len());
            for (k, v) in sorted {
                out.insert(k, v);
            }
            Value::Object(out)
        }
        Value::Array(items) => {
            Value::Array(items.into_iter().map(canonicalize_json_value).collect())
        }
        other => other,
    }
}

/// Encodes `payload` into a deterministic canonical JSON string with sorted keys.
pub fn encode_canonical_payload(payload: &NodePayload) -> BistreResult<String> {
    let raw = serde_json::to_value(payload)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "dag_payload_value"))?;
    let canonical = canonicalize_json_value(raw);
    serde_json::to_string(&canonical)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "dag_payload_encode"))
}

/// Computes the deterministic content-addressed [`NodeId`] over `(kind, parents, payload)`.
///
/// Identical `(kind, parents, payload)` inputs always produce the exact same [`NodeId`],
/// while any change to kind, parent list, parent order, or payload changes the digest.
pub fn compute_node_id(
    kind: NodeKind,
    parents: &[NodeId],
    payload: &NodePayload,
) -> BistreResult<NodeId> {
    let canonical_payload = encode_canonical_payload(payload)?;
    let mut hasher = blake3::Hasher::new();
    hasher.update(DOMAIN_TAG);
    hash_len_prefixed(&mut hasher, kind.as_str().as_bytes());
    let parent_count = u64::try_from(parents.len()).unwrap_or(u64::MAX);
    hasher.update(&parent_count.to_le_bytes());
    for parent in parents {
        hash_len_prefixed(&mut hasher, parent.as_str().as_bytes());
    }
    hash_len_prefixed(&mut hasher, canonical_payload.as_bytes());
    Ok(NodeId::from_hash(hasher.finalize()))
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
