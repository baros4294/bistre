//! Content-addressed attachment blob storage, bounded reads, encoding, token estimation,
//! and shared extraction primitives.

use bistre_protocol::ThinDeserialize;
use std::io::Read as _;
use std::path::{Path, PathBuf};

use base64::Engine as _;
use bistre_protocol::{
    AttachmentInput, BistreError, BistreResult, DiagnosticKey, ProviderDialect, StoredAttachment,
};
use uuid::Uuid;

use crate::attachments::{
    ANTHROPIC_MAX_INLINE_IMAGE_BASE64_BYTES, MAX_ATTACHMENT_BYTES, MAX_EXTRACTED_TEXT_BYTES,
    MAX_INLINE_BYTES, infer_mime_type, inline_byte_limit_for_attachment, is_office_document,
    is_pdf_document, is_text_like, safe_extension,
};
use crate::office_text::{extract_office_text, extract_pdf_text};
use crate::tokenizer::count_tokens_for_model;
use crate::tool_spill::err_internal;
use bistre_platform::net::is_windows_unc_path;

/// Copies a user-selected local file into `<data_dir>/attachments/<blake3>.<ext>` atomically.
pub fn ingest_attachment(
    data_dir: &Path,
    input: &AttachmentInput,
) -> BistreResult<StoredAttachment> {
    let local = input.local_path.trim();
    if local.is_empty() || is_windows_unc_path(local) {
        return Err(crate::tool_spill::err_invalid("attachment_path_rejected"));
    }
    let src_path = Path::new(local);
    let bytes =
        crate::platform::storage_gc::read_file_bounded_once(src_path, MAX_ATTACHMENT_BYTES)?;
    let name = if input.name.trim().is_empty() {
        src_path
            .file_name()
            .and_then(|n| n.to_str())
            .unwrap_or("attachment")
            .to_owned()
    } else {
        input.name.trim().to_owned()
    };
    let mime_type = infer_mime_type(&name, &input.mime_type, &bytes);
    store_attachment_bytes(data_dir, name, mime_type, &bytes)
}

/// Result of storing an attachment blob, recording the path when this call created a new file.
pub(crate) struct StoredAttachmentBlob {
    pub(crate) attachment: StoredAttachment,
    pub(crate) created_path: Option<PathBuf>,
}

/// Writes `bytes` using a precomputed `blake3_hex` digest to
/// `<data_dir>/attachments/<blake3>.<ext>` atomically when absent, reporting the created path
/// (or `None` when an identical deduplicated blob was already present on disk).
pub(crate) fn store_attachment_bytes_hashed(
    data_dir: &Path,
    name: String,
    mime_type: String,
    bytes: &[u8],
    blake3_hex: String,
) -> BistreResult<StoredAttachmentBlob> {
    let ext = safe_extension(&name);
    let dest_dir = data_dir.join("attachments");
    bistre_protocol::ensure_private_dir(&dest_dir).map_err(|_| err_internal("attachment_dir"))?;
    let dest_path = dest_dir.join(format!("{blake3_hex}.{ext}"));
    let created_path = if std::fs::symlink_metadata(&dest_path).is_err() {
        if let Err(err) = bistre_protocol::atomic_write_bytes_private(&dest_path, bytes) {
            tracing::debug!(error = %err, "atomic attachment write failed");
            return Err(err_internal("attachment_store"));
        }
        Some(dest_path)
    } else {
        None
    };
    Ok(StoredAttachmentBlob {
        attachment: StoredAttachment {
            id: format!("att_{}", Uuid::now_v7()),
            name,
            mime_type,
            blob_rel_path: format!("attachments/{blake3_hex}.{ext}"),
            size_bytes: u64::try_from(bytes.len()).unwrap_or(u64::MAX),
            blake3_hex,
        },
        created_path,
    })
}

/// Writes `bytes` to `<data_dir>/attachments/<blake3>.<ext>` atomically (once per content)
/// and returns its record; the extension comes from `name`.
pub fn store_attachment_bytes(
    data_dir: &Path,
    name: String,
    mime_type: String,
    bytes: &[u8],
) -> BistreResult<StoredAttachment> {
    let blake3_hex = blake3::hash(bytes).to_hex().to_string();
    store_attachment_bytes_hashed(data_dir, name, mime_type, bytes, blake3_hex)
        .map(|stored| stored.attachment)
}

/// Resolves a stored attachment's relative blob path safely inside `<data_dir>/attachments/`.
pub fn resolve_blob_path(data_dir: &Path, att: &StoredAttachment) -> Option<PathBuf> {
    let clean = att.blob_rel_path.replace('\\', "/");
    let rest = clean.strip_prefix("attachments/")?;
    if rest.is_empty() || rest.contains('/') || rest.contains("..") || rest.contains(':') {
        return None;
    }
    Some(data_dir.join("attachments").join(rest))
}

/// Reads bounded attachment bytes from `<data_dir>/attachments/` via a single descriptor.
pub fn read_attachment_bytes(
    data_dir: &Path,
    att: &StoredAttachment,
    max_bytes: usize,
) -> Option<Vec<u8>> {
    let path = resolve_blob_path(data_dir, att)?;
    let limit = u64::try_from(max_bytes).unwrap_or(u64::MAX);
    match crate::platform::storage_gc::read_file_bounded_once(&path, limit) {
        Ok(bytes) => Some(bytes),
        Err(err) if err.detail_code.as_deref() == Some("attachment_too_large") => None,
        Err(err) => {
            tracing::warn!(
                key = DiagnosticKey::StorageIoError.as_key(),
                attachment = %att.id,
                "attachment unreadable: {}",
                err.detail_code.as_deref().unwrap_or("")
            );
            None
        }
    }
}

#[derive(ThinDeserialize)]
struct NodeAttachmentsMeta {
    #[thin_serde(default)]
    attachments: Vec<StoredAttachment>,
}

/// Parses `StoredAttachment` entries persisted inside a node's `provider_meta_json`.
pub fn parse_node_attachments(provider_meta_json: Option<&str>) -> Vec<StoredAttachment> {
    let Some(raw) = provider_meta_json else {
        return Vec::new();
    };
    if !raw.contains("attachments") && !raw.contains('\\') {
        return Vec::new();
    }
    match serde_json::from_str::<NodeAttachmentsMeta>(raw) {
        Ok(meta) => meta.attachments,
        Err(err) => {
            tracing::debug!(error = %err, "parse node attachments failed");
            Vec::new()
        }
    }
}

/// Estimates prompt tokens contributed by a stored attachment for the 7-category context gauge.
pub fn estimate_attachment_tokens(data_dir: &Path, att: &StoredAttachment) -> u64 {
    estimate_attachment_tokens_for_model(data_dir, att, None)
}

/// Estimates prompt tokens contributed by a stored attachment calibrated for `model_id`.
pub fn estimate_attachment_tokens_for_model(
    data_dir: &Path,
    att: &StoredAttachment,
    model_id: Option<&str>,
) -> u64 {
    if att.mime_type.starts_with("image/") {
        return 768;
    }
    if att.mime_type.starts_with("audio/") || att.mime_type.starts_with("video/") {
        return (att.size_bytes / 16_000).clamp(256, 8_192);
    }
    if is_text_like(&att.mime_type, &att.name)
        && let Some(bytes) = read_attachment_bytes(data_dir, att, MAX_EXTRACTED_TEXT_BYTES)
        && let Ok(text) = String::from_utf8(bytes)
    {
        return count_tokens_for_model(&text, model_id);
    }
    if is_office_document(&att.mime_type, &att.name)
        && let Some(bytes) = read_attachment_bytes(data_dir, att, MAX_INLINE_BYTES)
        && let Some(text) = extract_office_text(&bytes, &safe_extension(&att.name))
    {
        return count_tokens_for_model(&text, model_id);
    }
    (att.size_bytes / 64).clamp(256, 16_384)
}

/// Encodes a stored attachment's bytes as standard base64 when within `MAX_INLINE_BYTES`.
pub fn read_attachment_base64(data_dir: &Path, att: &StoredAttachment) -> Option<String> {
    let bytes = read_attachment_bytes(data_dir, att, MAX_INLINE_BYTES)?;
    Some(base64::engine::general_purpose::STANDARD.encode(bytes))
}

/// Encodes a stored attachment as standard base64 enforcing dialect-specific inline ceilings
/// (failing closed when an Anthropic image exceeds `5 MiB` raw or base64).
pub fn read_attachment_base64_for_dialect(
    data_dir: &Path,
    att: &StoredAttachment,
    dialect: ProviderDialect,
) -> BistreResult<String> {
    let not_sent = |detail| BistreError::with_detail(DiagnosticKey::AttachmentNotSent, detail);
    let anth_img = dialect == ProviderDialect::Anthropic && att.mime_type.starts_with("image/");
    let limit = u64::try_from(inline_byte_limit_for_attachment(att, dialect)).unwrap_or(u64::MAX);
    let path =
        resolve_blob_path(data_dir, att).ok_or_else(|| not_sent("attachment_path_rejected"))?;
    let bytes =
        crate::platform::storage_gc::read_file_bounded_once(&path, limit).map_err(|err| {
            let detail = if err.detail_code.as_deref() != Some("attachment_too_large") {
                "attachment_unreadable"
            } else if anth_img {
                "anthropic_inline_image_exceeds_5mb"
            } else {
                "attachment_too_large"
            };
            not_sent(detail)
        })?;
    let encoded = base64::engine::general_purpose::STANDARD.encode(&bytes);
    if anth_img && encoded.len() > ANTHROPIC_MAX_INLINE_IMAGE_BASE64_BYTES {
        return Err(not_sent("anthropic_inline_image_exceeds_5mb"));
    }
    Ok(encoded)
}

/// Formats a plain-text, Office, or PDF attachment as a clean markdown text block.
pub fn read_attachment_as_text_block(data_dir: &Path, att: &StoredAttachment) -> Option<String> {
    if is_text_like(&att.mime_type, &att.name) {
        let bytes = read_attachment_bytes(data_dir, att, MAX_EXTRACTED_TEXT_BYTES)?;
        let text = String::from_utf8_lossy(&bytes);
        let (name, mime) = (&att.name, &att.mime_type);
        return Some(format!(
            "[Attached file: {name} ({mime})]\n```\n{text}\n```"
        ));
    }
    let extracted = if is_office_document(&att.mime_type, &att.name) {
        let bytes = read_attachment_bytes(data_dir, att, MAX_INLINE_BYTES)?;
        extract_office_text(&bytes, &safe_extension(&att.name))?
    } else if is_pdf_document(&att.mime_type, &att.name) {
        let bytes = read_attachment_bytes(data_dir, att, MAX_INLINE_BYTES)?;
        match extract_pdf_text(&bytes) {
            Ok(text) => text,
            Err(err) => {
                tracing::warn!(key = err.key.as_key(), name = %att.name, "pdf extraction failed");
                return None;
            }
        }
    } else {
        return None;
    };
    Some(format!(
        "[Attached document: {} ({})]\n{extracted}",
        att.name, att.mime_type
    ))
}

pub(crate) fn push_bounded(out: &mut String, text: &str, max_bytes: usize) -> bool {
    let rem = max_bytes.saturating_sub(out.len());
    let end = if text.len() <= rem {
        text.len()
    } else {
        text.floor_char_boundary(rem)
    };
    out.push_str(text.get(..end).unwrap_or(""));
    end == text.len() && out.len() < max_bytes
}

pub(crate) fn finalize_extracted_text(out: &str) -> Option<String> {
    let trimmed = out.trim();
    if trimmed.is_empty() {
        None
    } else if trimmed.len() > MAX_EXTRACTED_TEXT_BYTES {
        let prefix = trimmed.get(..trimmed.floor_char_boundary(MAX_EXTRACTED_TEXT_BYTES))?;
        Some(format!("{prefix}\n[...truncated...]"))
    } else {
        Some(trimmed.to_owned())
    }
}

pub(crate) fn inflate_zlib_bounded(data: &[u8], max_bytes: usize) -> Option<Vec<u8>> {
    let (&cmf, &flg) = (data.first()?, data.get(1)?);
    let hdr_ok = (cmf & 0x0f) == 8 && (cmf >> 4) <= 7 && (flg & 0x20) == 0;
    if !hdr_ok || !(u16::from(cmf) * 256 + u16::from(flg)).is_multiple_of(31) {
        return None;
    }
    let raw = data.get(2..)?;
    let mut out = Vec::new();
    let cap = u64::try_from(max_bytes).unwrap_or(0);
    flate2::read::DeflateDecoder::new(raw)
        .take(cap)
        .read_to_end(&mut out)
        .is_ok()
        .then_some(out)
}

pub(crate) fn parse_hex_bytes(hex: &[u8]) -> Vec<u8> {
    let mut nibs = hex.iter().filter_map(|&b| match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    });
    std::iter::from_fn(|| Some((nibs.next()? << 4) | nibs.next().unwrap_or(0))).collect()
}

pub(crate) fn decode_utf16be(bytes: &[u8]) -> String {
    let (chunks, _) = bytes.as_chunks::<2>();
    let u = chunks.iter().map(|&pair| u16::from_be_bytes(pair));
    char::decode_utf16(u)
        .map(|r| r.unwrap_or('\u{FFFD}'))
        .collect()
}
