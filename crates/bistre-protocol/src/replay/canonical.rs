//! Canonical JSON normalization and BLAKE3 content addressing for [`ReplayBundle`].

use serde_json::Value;

use crate::{BistreError, BistreResult, DiagnosticKey, NodeRole, ProviderDialect};

use super::canonical_ser::write_canonical_json_value;
use super::{REPLAY_BUNDLE_SCHEMA_VERSION, ReplayBundle, RequestFingerprint};

/// Domain separation tag for sealing a [`ReplayBundle`].
pub const REPLAY_BUNDLE_DOMAIN_TAG: &[u8] = b"bistre.replay.bundle.v1\0";
/// Domain separation tag for computing a [`RequestFingerprint`].
pub const REPLAY_REQUEST_DOMAIN_TAG: &[u8] = b"bistre.replay.request.v1\0";
/// Domain separation tag for canonical tool argument digests.
const REPLAY_ARGS_DOMAIN_TAG: &[u8] = b"bistre.replay.args.v1\0";

fn hash_len_prefixed(hasher: &mut blake3::Hasher, bytes: &[u8]) {
    let len = u64::try_from(bytes.len()).unwrap_or(u64::MAX);
    hasher.update(&len.to_le_bytes());
    hasher.update(bytes);
}

fn write_canonical_json_slice(items: &[Value], out: &mut String) {
    out.push('[');
    for (i, item) in items.iter().enumerate() {
        if i > 0 {
            out.push(',');
        }
        write_canonical_json(item, out);
    }
    out.push(']');
}

fn write_canonical_json(value: &Value, out: &mut String) {
    match value {
        Value::Null => out.push_str("null"),
        Value::Bool(b) => out.push_str(if *b { "true" } else { "false" }),
        Value::Number(n) => out.push_str(&n.to_string()),
        Value::String(s) => {
            if let Ok(encoded) = serde_json::to_string(s) {
                out.push_str(&encoded);
            }
        }
        Value::Array(items) => write_canonical_json_slice(items, out),
        Value::Object(map) => {
            let mut keys: Vec<&String> = map.keys().collect();
            keys.sort_unstable();
            out.push('{');
            for (i, key) in keys.iter().enumerate() {
                if i > 0 {
                    out.push(',');
                }
                if let Ok(encoded_key) = serde_json::to_string(*key) {
                    out.push_str(&encoded_key);
                }
                out.push(':');
                if let Some(val) = map.get(*key) {
                    write_canonical_json(val, out);
                }
            }
            out.push('}');
        }
    }
}

/// Produces a deterministic JSON string with all object keys sorted lexicographically.
#[must_use]
pub fn canonicalize_json_value(value: &Value) -> String {
    let mut out = String::with_capacity(128);
    write_canonical_json(value, &mut out);
    out
}

/// Computes a 64-character lowercase hex BLAKE3 digest of a canonically normalized JSON value.
#[must_use]
pub fn digest_canonical_json(value: &Value) -> String {
    let canonical = canonicalize_json_value(value);
    blake3_hex(REPLAY_ARGS_DOMAIN_TAG, canonical.as_bytes())
}

/// Computes a 64-character lowercase hex BLAKE3 digest of already-canonicalized JSON bytes.
#[must_use]
pub fn digest_canonical_json_bytes(canonical_bytes: &[u8]) -> String {
    blake3_hex(REPLAY_ARGS_DOMAIN_TAG, canonical_bytes)
}

/// Computes a 64-character lowercase hex BLAKE3 digest of a JSON value slice serialized as a
/// canonical JSON array, matching `digest_canonical_json(&Value::Array(items.to_vec()))`
/// without cloning the slice.
#[must_use]
pub fn digest_canonical_json_slice(items: &[Value]) -> String {
    let mut canonical = String::with_capacity(128);
    write_canonical_json_slice(items, &mut canonical);
    digest_canonical_json_bytes(canonical.as_bytes())
}

fn blake3_hex(tag: &[u8], payload: &[u8]) -> String {
    let mut hasher = blake3::Hasher::new();
    hasher.update(tag);
    hash_len_prefixed(&mut hasher, payload);
    hasher.finalize().to_hex().to_string()
}

fn is_lower_hex_32(s: &str) -> bool {
    s.len() == 32 && s.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

/// Replaces ephemeral 32-hex CSPRNG nonces inside `<untrusted_data_<nonce>` and
/// `</untrusted_data_<nonce>>` tags with a deterministic placeholder while preserving
/// tag structure, `source="..."` attributes, and payload bytes.
fn normalize_ephemeral_untrusted_nonces(input: &str) -> String {
    const PREFIX: &str = "untrusted_data_";
    if !input.contains(PREFIX) {
        return input.to_owned();
    }
    let mut out = String::with_capacity(input.len());
    let mut rest = input;
    while let Some(pos) = rest.find(PREFIX) {
        let before_end = pos.saturating_add(PREFIX.len());
        if let Some(head) = rest.get(..before_end) {
            out.push_str(head);
        }
        let after = rest.get(before_end..).unwrap_or("");
        if let Some(nonce) = after.get(..32)
            && is_lower_hex_32(nonce)
        {
            out.push_str("NONCE");
            rest = after.get(32..).unwrap_or("");
        } else {
            rest = after;
        }
    }
    out.push_str(rest);
    out
}

/// Computes a deterministic, credential-free [`RequestFingerprint`] over semantic request fields.
#[must_use]
pub fn compute_request_fingerprint(
    dialect: ProviderDialect,
    model: &str,
    system_prompt: &str,
    history: &[(NodeRole, &str)],
    tools_hash: &str,
    previous_server_id: Option<&str>,
) -> RequestFingerprint {
    let system_prompt_hash = blake3_hex(b"bistre.replay.sys.v1\0", system_prompt.as_bytes());
    let mut hist_hasher = blake3::Hasher::new();
    hist_hasher.update(b"bistre.replay.history.v1\0");
    for (role, content) in history {
        let normalized = normalize_ephemeral_untrusted_nonces(content);
        hash_len_prefixed(&mut hist_hasher, role.as_str().as_bytes());
        hash_len_prefixed(&mut hist_hasher, normalized.as_bytes());
    }
    let history_hash = hist_hasher.finalize().to_hex().to_string();

    let mut req_hasher = blake3::Hasher::new();
    req_hasher.update(REPLAY_REQUEST_DOMAIN_TAG);
    hash_len_prefixed(&mut req_hasher, dialect.as_str().as_bytes());
    hash_len_prefixed(&mut req_hasher, model.as_bytes());
    hash_len_prefixed(&mut req_hasher, system_prompt_hash.as_bytes());
    hash_len_prefixed(&mut req_hasher, history_hash.as_bytes());
    hash_len_prefixed(&mut req_hasher, tools_hash.as_bytes());
    match previous_server_id {
        Some(prev) => {
            req_hasher.update(&[1]);
            hash_len_prefixed(&mut req_hasher, prev.as_bytes());
        }
        None => {
            req_hasher.update(&[0]);
        }
    }
    let digest = req_hasher.finalize().to_hex().to_string();
    RequestFingerprint {
        digest,
        dialect,
        model: model.to_owned(),
        system_prompt_hash,
        history_hash,
        tools_hash: tools_hash.to_owned(),
        previous_server_id: previous_server_id.map(str::to_owned),
        message_count: u32::try_from(history.len()).unwrap_or(u32::MAX),
    }
}

/// Computes the canonical 64-character lowercase hex BLAKE3 digest for a [`ReplayBundle`].
pub fn compute_bundle_content_hash(bundle: &ReplayBundle) -> BistreResult<String> {
    let map_err =
        |_| BistreError::with_detail(DiagnosticKey::InternalError, "replay_bundle_canonical");
    let mut canonical = Vec::with_capacity(512);
    canonical.extend_from_slice(br#"{"bundle_id":"#);
    write_canonical_json_value(&bundle.bundle_id, &mut canonical).map_err(map_err)?;
    canonical.extend_from_slice(br#","exchanges":"#);
    write_canonical_json_value(&bundle.exchanges, &mut canonical).map_err(map_err)?;
    canonical.extend_from_slice(br#","lineage":"#);
    write_canonical_json_value(&bundle.lineage, &mut canonical).map_err(map_err)?;
    canonical.extend_from_slice(br#","schema_version":"#);
    write_canonical_json_value(&bundle.schema_version, &mut canonical).map_err(map_err)?;
    canonical.extend_from_slice(br#","tool_executions":"#);
    write_canonical_json_value(&bundle.tool_executions, &mut canonical).map_err(map_err)?;
    canonical.push(b'}');

    let mut hasher = blake3::Hasher::new();
    hasher.update(REPLAY_BUNDLE_DOMAIN_TAG);
    hash_len_prefixed(&mut hasher, &canonical);
    Ok(hasher.finalize().to_hex().to_string())
}

fn is_valid_lower_hex_64(raw: &str) -> bool {
    raw.len() == 64 && raw.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

/// Validates schema version, digest syntax, and exact BLAKE3 content hash of a [`ReplayBundle`].
pub fn verify_bundle_integrity(bundle: &ReplayBundle) -> BistreResult<()> {
    if bundle.schema_version != REPLAY_BUNDLE_SCHEMA_VERSION {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            format!(
                "replay_unsupported_schema:expected={REPLAY_BUNDLE_SCHEMA_VERSION},actual={}",
                bundle.schema_version
            ),
        ));
    }
    if !is_valid_lower_hex_64(&bundle.content_hash) {
        return Err(BistreError::with_detail(
            DiagnosticKey::CryptoSignatureInvalid,
            "replay_invalid_content_hash_format",
        ));
    }
    let computed = compute_bundle_content_hash(bundle)?;
    if computed != bundle.content_hash {
        return Err(BistreError::with_detail(
            DiagnosticKey::CryptoSignatureInvalid,
            format!(
                "replay_hash_mismatch:expected={},actual={computed}",
                bundle.content_hash
            ),
        ));
    }
    Ok(())
}
