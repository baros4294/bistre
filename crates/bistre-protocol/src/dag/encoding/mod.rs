//! Deterministic canonical encoding and BLAKE3 content addressing for [`DagNode`](super::DagNode).
//!
//! Serializes `NodePayload` directly in lexicographic key order without building intermediate
//! `serde_json::Value` DOM trees or `BTreeMap`s, eliminating 3x DOM canonicalization overhead.

mod canonical;

use std::cell::RefCell;

use crate::{BistreError, BistreResult, DiagnosticKey};

use super::{NodeId, NodeKind, NodePayload};

pub use canonical::encode_canonical_payload;
use canonical::{serialize_canonical_payload, serialize_canonical_payload_into};

const DOMAIN_TAG_V2: &[u8] = b"bistre.dag.node.v2\0";
const MAX_RETAINED_SCRATCH_CAP: usize = 64 * 1024;

thread_local! {
    static ENCODE_SCRATCH: RefCell<Vec<u8>> = RefCell::new(Vec::with_capacity(512));
}

pub(super) fn push_node_id_hex(buf: &mut Vec<u8>, id: &NodeId) {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = [0_u8; 64];
    for (i, &byte) in id.as_bytes().iter().enumerate() {
        let pos = i * 2;
        if let (Some(&hi), Some(&lo)) = (
            HEX.get(usize::from(byte >> 4)),
            HEX.get(usize::from(byte & 0x0f)),
        ) {
            if let Some(dst) = out.get_mut(pos) {
                *dst = hi;
            }
            if let Some(dst) = out.get_mut(pos + 1) {
                *dst = lo;
            }
        }
    }
    buf.extend_from_slice(&out);
}

fn push_len_prefixed(buf: &mut Vec<u8>, bytes: &[u8]) {
    let len = u64::try_from(bytes.len()).unwrap_or(u64::MAX);
    buf.extend_from_slice(&len.to_le_bytes());
    buf.extend_from_slice(bytes);
}

fn hash_len_prefixed(hasher: &mut blake3::Hasher, bytes: &[u8]) {
    let len = u64::try_from(bytes.len()).unwrap_or(u64::MAX);
    hasher.update(&len.to_le_bytes());
    hasher.update(bytes);
}

/// Computes the canonical 32-byte BLAKE3 digest of `payload` over its canonical JSON encoding.
pub fn compute_payload_digest(payload: &NodePayload) -> BistreResult<[u8; 32]> {
    with_encode_scratch(|buf| {
        buf.clear();
        serialize_canonical_payload_into(payload, buf)?;
        Ok(*blake3::hash(buf).as_bytes())
    })
}

/// Computes the deterministic v2 [`NodeId`] from `(thread_id, kind, parents, payload_digest)`
/// without re-serializing or re-hashing the payload.
#[must_use]
pub fn compute_node_id_from_digest(
    thread_id: &str,
    kind: NodeKind,
    parents: &[NodeId],
    payload_digest: &[u8; 32],
) -> NodeId {
    let mut hasher = blake3::Hasher::new();
    hasher.update(DOMAIN_TAG_V2);
    hash_len_prefixed(&mut hasher, thread_id.as_bytes());
    hash_len_prefixed(&mut hasher, kind.as_str().as_bytes());
    let parent_count = u64::try_from(parents.len()).unwrap_or(u64::MAX);
    hasher.update(&parent_count.to_le_bytes());
    for parent in parents {
        hasher.update(parent.as_bytes());
    }
    hasher.update(payload_digest);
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
    let payload_digest = *blake3::hash(&bytes).as_bytes();
    let id = compute_node_id_from_digest(thread_id, kind, parents, &payload_digest);
    let json = String::from_utf8(bytes)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "dag_payload_utf8"))?;
    Ok((id, json))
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
    buf.extend_from_slice(DOMAIN_TAG_V2);
    push_len_prefixed(buf, thread_id.as_bytes());
    buf.len()
}

pub(super) fn compute_payload_digest_into(
    buf: &mut Vec<u8>,
    payload: &NodePayload,
) -> BistreResult<[u8; 32]> {
    buf.clear();
    serialize_canonical_payload_into(payload, buf)?;
    Ok(*blake3::hash(buf).as_bytes())
}

pub(super) fn compute_node_id_with_prefix_digest(
    buf: &mut Vec<u8>,
    prefix_len: usize,
    kind: NodeKind,
    parents: &[NodeId],
    payload_digest: &[u8; 32],
) -> NodeId {
    buf.truncate(prefix_len);
    push_len_prefixed(buf, kind.as_str().as_bytes());
    let parent_count = u64::try_from(parents.len()).unwrap_or(u64::MAX);
    buf.extend_from_slice(&parent_count.to_le_bytes());
    for parent in parents {
        buf.extend_from_slice(parent.as_bytes());
    }
    buf.extend_from_slice(payload_digest);
    NodeId::from_hash(blake3::hash(buf))
}

pub(super) fn compute_single_parent_node_id_from_digest(
    buf: &mut Vec<u8>,
    prefix_len: usize,
    kind: NodeKind,
    parent: &NodeId,
    payload_digest: &[u8; 32],
) -> NodeId {
    buf.truncate(prefix_len);
    push_len_prefixed(buf, kind.as_str().as_bytes());
    buf.extend_from_slice(&1_u64.to_le_bytes());
    buf.extend_from_slice(parent.as_bytes());
    buf.extend_from_slice(payload_digest);
    NodeId::from_hash(blake3::hash(buf))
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
    with_encode_scratch(|buf| {
        let payload_digest = compute_payload_digest_into(buf, payload)?;
        let prefix_len = write_thread_prefix(buf, thread_id);
        Ok(compute_node_id_with_prefix_digest(
            buf,
            prefix_len,
            kind,
            parents,
            &payload_digest,
        ))
    })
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
