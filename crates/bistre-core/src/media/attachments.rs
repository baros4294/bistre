//! Native multimodal, PDF, Office (`.docx`/`.xlsx`/`.pptx`/`.odt`/`.ods`/`.odp`), audio, video,
//! and plain-text attachment ingestion, pure-Rust Office/PDF extraction, and provider Files API.
//!
//! All reads are size-bounded, UNC paths are rejected fail-closed, and blobs are stored
//! content-addressed under `<data_dir>/attachments/<blake3_hex>.<ext>` via atomic temp/sync/rename.

use std::collections::HashMap;
use std::path::Path;
use std::time::Duration;

use bistre_protocol::{ProviderDialect, StoredAttachment};

pub use crate::attachment_upload::{
    AnthropicImageDelivery, UploadedAttachmentRefs, delete_remote_file, gemini_upload_file,
    prepare_anthropic_image_delivery, preupload_attachments_for_dialect, upload_provider_file_api,
};
pub(crate) use crate::media::attachment_cache::{
    clear_remote_file_cache, evict_remote_file_cache_async, lookup_remote_cache_async,
    store_remote_cache_async,
};
pub use crate::media::attachment_cache::{evict_remote_file_cache, remote_file_cache_key};
#[cfg(test)]
pub(crate) use crate::media::attachment_cache::{lookup_remote_cache, store_remote_cache};
pub(crate) use crate::media::attachment_storage::{
    decode_utf16be, finalize_extracted_text, inflate_zlib_bounded, parse_hex_bytes, push_bounded,
    store_attachment_bytes_hashed,
};
pub use crate::media::attachment_storage::{
    estimate_attachment_tokens, estimate_attachment_tokens_for_model, ingest_attachment,
    parse_node_attachments, read_attachment_as_text_block, read_attachment_base64,
    read_attachment_base64_for_dialect, read_attachment_bytes, resolve_blob_path,
    store_attachment_bytes,
};
pub use crate::office_text::{extract_office_text, extract_pdf_text};

/// Hard upload limit per attachment (`50 MiB`).
pub const MAX_ATTACHMENT_BYTES: u64 = 50 * 1024 * 1024;
/// Maximum file size sent inline as base64 (`16 MiB`); larger files use Files API where available.
pub const MAX_INLINE_BYTES: usize = 16 * 1024 * 1024;
/// Anthropic ceiling (`5 MiB`) enforced on inline base64 image payloads.
pub const ANTHROPIC_MAX_INLINE_IMAGE_BASE64_BYTES: usize = 5 * 1024 * 1024;
/// Conservative raw-byte cap (`3.75 MiB`) so base64 encoding never exceeds Anthropic's `5 MiB` cap.
pub const ANTHROPIC_MAX_INLINE_IMAGE_BYTES: usize =
    (ANTHROPIC_MAX_INLINE_IMAGE_BASE64_BYTES / 4) * 3;
/// Maximum extracted text size for text/code, Office XML, or PDF fallback (`512 KiB`).
pub const MAX_EXTRACTED_TEXT_BYTES: usize = 512 * 1024;
/// Maximum decompressed bytes read from any single Office ZIP archive or PDF (zip-bomb guard).
pub(crate) const MAX_OFFICE_ZIP_BYTES: usize = 4 * 1024 * 1024;
/// Maximum number of ZIP entries or PDF streams inspected per document.
pub(crate) const MAX_OFFICE_ZIP_ENTRIES: usize = 256;
/// Gemini Files API retains uploads for 48 hours; reuse cached URIs for 40 hours.
pub(crate) const GEMINI_URI_TTL_MS: u64 = 40 * 3_600 * 1_000;
/// `OpenAI` & Anthropic Files API cache reuse window (24 hours when `store: true`).
pub(crate) const REMOTE_FILE_TTL_MS: u64 = 24 * 3_600 * 1_000;
/// Max time spent polling Gemini `PROCESSING -> ACTIVE` per file.
pub(crate) const GEMINI_POLL_MAX_WAIT: Duration = Duration::from_mins(1);
const OFFICE_EXTS: &str = "docx dotx doc xlsx xls pptx ppt odt ods odp";
const TEXT_LIKE_EXTS: &str = "txt md markdown csv tsv json xml yaml yml toml html htm css js ts tsx jsx py rs dart go java kt c cpp h hpp sh ps1 sql log ini cfg";

/// Canonical MIME type: the caller's specific type, else the extension's, else the file's
/// leading bytes (`head`): a signature, or `text/plain` only when the bytes read as text,
/// else `application/octet-stream` (binary is never sent as text).
pub fn infer_mime_type(file_name: &str, supplied: &str, head: &[u8]) -> String {
    const EXT_MIMES: &str = "png=image/png jpg=image/jpeg jpeg=image/jpeg webp=image/webp gif=image/gif pdf=application/pdf docx=application/vnd.openxmlformats-officedocument.wordprocessingml.document dotx=application/vnd.openxmlformats-officedocument.wordprocessingml.template doc=application/msword xlsx=application/vnd.openxmlformats-officedocument.spreadsheetml.sheet xls=application/vnd.ms-excel pptx=application/vnd.openxmlformats-officedocument.presentationml.presentation ppt=application/vnd.ms-powerpoint odt=application/vnd.oasis.opendocument.text ods=application/vnd.oasis.opendocument.spreadsheet odp=application/vnd.oasis.opendocument.presentation mp3=audio/mpeg wav=audio/wav ogg=audio/ogg m4a=audio/mp4 flac=audio/flac aac=audio/aac mp4=video/mp4 webm=video/webm mov=video/quicktime csv=text/csv tsv=text/tab-separated-values md=text/markdown markdown=text/markdown json=application/json xml=application/xml html=text/html htm=text/html css=text/css yaml=text/yaml yml=text/yaml zip=application/zip heic=image/heic heif=image/heif avif=image/avif";
    const TEXT_EXTS: &str = "txt log ini toml rs py js ts dart sh";
    let clean_supplied = supplied.trim().to_ascii_lowercase();
    if !clean_supplied.is_empty() && clean_supplied != "application/octet-stream" {
        return clean_supplied;
    }
    let ext = Path::new(file_name)
        .extension()
        .and_then(|e| e.to_str())
        .map_or_default(str::to_ascii_lowercase);
    if let Some(mime) = EXT_MIMES
        .split_ascii_whitespace()
        .find_map(|p| p.split_once('=').filter(|(k, _)| *k == ext).map(|(_, v)| v))
        .or_else(|| {
            TEXT_EXTS
                .split_ascii_whitespace()
                .any(|k| k == ext)
                .then_some("text/plain")
        })
    {
        return mime.to_owned();
    }
    let head = head.get(..crate::mime_sniff::SNIFF_BYTES).unwrap_or(head);
    let fallback = if crate::mime_sniff::looks_like_text(head) {
        "text/plain"
    } else {
        "application/octet-stream"
    };
    crate::mime_sniff::sniff(head)
        .unwrap_or(fallback)
        .to_owned()
}

/// The note sent to the model in place of an attachment it cannot get (never a silent
/// drop). Written to the model, not the UI.
pub fn attachment_not_sent_note(att: &StoredAttachment) -> String {
    format!(
        "[Attachment {} ({}) could not be sent: the file is missing or too large]",
        att.name, att.mime_type
    )
}

/// Pre-extracts readable text blocks keyed by attachment filename and remote `file_id` so
/// `Http400Heal::FallbackInputFileToExtractedText` substitutes real document content when an
/// endpoint rejects native `input_file` parts.
pub fn extract_input_file_fallbacks<S: std::hash::BuildHasher>(
    data_dir: &Path,
    history: &[bistre_protocol::NodeRecord],
    refs: &HashMap<String, String, S>,
) -> HashMap<String, String> {
    let mut out = HashMap::new();
    for node in history
        .iter()
        .filter(|n| n.role == bistre_protocol::NodeRole::User)
    {
        for att in parse_node_attachments(node.provider_meta_json.as_deref()) {
            let extractable = is_pdf_document(&att.mime_type, &att.name)
                || is_office_document(&att.mime_type, &att.name)
                || is_text_like(&att.mime_type, &att.name);
            if extractable && let Some(block) = read_attachment_as_text_block(data_dir, &att) {
                if let Some(fid) = refs.get(&att.blake3_hex) {
                    out.insert(fid.clone(), block.clone());
                }
                out.insert(att.name, block);
            }
        }
    }
    out
}

/// Maximum raw byte size permitted inline for `att` on `dialect` before Files API routing
/// or fail-closed rejection applies (Anthropic enforces a `5 MiB` inline image cap).
#[must_use]
pub fn inline_byte_limit_for_attachment(att: &StoredAttachment, dialect: ProviderDialect) -> usize {
    if dialect == ProviderDialect::Anthropic && att.mime_type.starts_with("image/") {
        ANTHROPIC_MAX_INLINE_IMAGE_BYTES
    } else {
        MAX_INLINE_BYTES
    }
}

/// Whether `att` can be delivered natively as media bytes to `(dialect, openrouter, reads)`.
#[must_use]
pub fn dialect_supports_attachment_natively(
    att: &StoredAttachment,
    dialect: ProviderDialect,
    openrouter: bool,
    reads: Option<crate::registry::ModalitySet>,
) -> bool {
    use crate::registry::Modality;
    if let Some(sub) = att.mime_type.strip_prefix("audio/") {
        let basic = matches!(sub, "wav" | "x-wav" | "wave" | "mpeg" | "mp3");
        let extra = matches!(
            sub,
            "ogg" | "flac" | "x-flac" | "aac" | "mp4" | "x-m4a" | "aiff" | "x-aiff"
        );
        return match dialect {
            ProviderDialect::GoogleGemini => true,
            ProviderDialect::OpenAi => basic,
            ProviderDialect::Anthropic | ProviderDialect::Unknown => false,
            ProviderDialect::CustomOpenAi => {
                reads.is_some_and(|r| r.contains(Modality::Audio))
                    && (basic || (openrouter && extra))
            }
        };
    }
    if att.mime_type.starts_with("video/") {
        return dialect == ProviderDialect::GoogleGemini
            || (dialect == ProviderDialect::CustomOpenAi
                && openrouter
                && reads.is_some_and(|r| r.contains(Modality::Video)));
    }
    true
}

/// Names of the attachments in `history` that cannot be sent natively (missing, too large
/// without an uploaded reference, or unsupported audio/video modality for the active target).
pub fn unsent_attachment_names_for_target<S: std::hash::BuildHasher>(
    data_dir: &Path,
    history: &[bistre_protocol::NodeRecord],
    refs: &HashMap<String, String, S>,
    dialect: ProviderDialect,
    openrouter: bool,
    reads: Option<crate::registry::ModalitySet>,
) -> Vec<String> {
    let mut names = Vec::new();
    for node in history
        .iter()
        .filter(|n| n.role == bistre_protocol::NodeRole::User)
    {
        for att in parse_node_attachments(node.provider_meta_json.as_deref()) {
            if refs.contains_key(&att.blake3_hex) {
                continue;
            }
            let limit =
                u64::try_from(inline_byte_limit_for_attachment(&att, dialect)).unwrap_or(u64::MAX);
            let size = resolve_blob_path(data_dir, &att).and_then(|p| match std::fs::metadata(p) {
                Ok(m) if m.is_file() => Some(m.len()),
                _ => None,
            });
            let too_large = size.is_some_and(|s| s > limit)
                && !is_text_like(&att.mime_type, &att.name)
                && !is_office_document(&att.mime_type, &att.name);
            let unsupported =
                !dialect_supports_attachment_natively(&att, dialect, openrouter, reads);
            if (size.is_none() || too_large || unsupported) && !names.contains(&att.name) {
                names.push(att.name.clone());
            }
        }
    }
    names
}

#[cfg(test)]
pub(crate) fn unsent_attachment_names_with_refs<S: std::hash::BuildHasher>(
    data_dir: &Path,
    history: &[bistre_protocol::NodeRecord],
    refs: &HashMap<String, String, S>,
) -> Vec<String> {
    unsent_attachment_names_for_target(
        data_dir,
        history,
        refs,
        ProviderDialect::GoogleGemini,
        false,
        None,
    )
}

/// Whether Gemini gets this attachment through its Files API. Office files never do (Gemini
/// rejects Office types; they go as extracted text).
pub fn gemini_needs_files_api(att: &StoredAttachment) -> bool {
    !is_office_document(&att.mime_type, &att.name)
        && (att.mime_type == "application/pdf"
            || att.mime_type.starts_with("audio/")
            || att.mime_type.starts_with("video/")
            || att.mime_type.starts_with("image/") && att.size_bytes > 4 * 1024 * 1024)
}

pub(crate) fn safe_extension(file_name: &str) -> String {
    let ext = Path::new(file_name)
        .extension()
        .and_then(|e| e.to_str())
        .unwrap_or("bin");
    let clean: String = ext
        .chars()
        .filter(char::is_ascii_alphanumeric)
        .take(12)
        .collect();
    if clean.is_empty() {
        "bin".to_owned()
    } else {
        clean.to_ascii_lowercase()
    }
}

pub(crate) fn is_pdf_document(mime: &str, name: &str) -> bool {
    mime.eq_ignore_ascii_case("application/pdf") || safe_extension(name) == "pdf"
}

/// Returns `true` when the MIME type or filename represents an Office / `OpenDocument` file.
pub fn is_office_document(mime: &str, name: &str) -> bool {
    let m = mime.to_ascii_lowercase();
    m.contains("officedocument")
        || m.contains("opendocument")
        || matches!(
            m.as_str(),
            "application/msword" | "application/vnd.ms-excel" | "application/vnd.ms-powerpoint"
        )
        || OFFICE_EXTS
            .split_ascii_whitespace()
            .any(|e| e == safe_extension(name))
}

/// Returns `true` when the MIME type or extension is a UTF-8 text/code/tabular format.
pub fn is_text_like(mime: &str, name: &str) -> bool {
    let m = mime.to_ascii_lowercase();
    m.starts_with("text/")
        || matches!(
            m.as_str(),
            "application/json" | "application/xml" | "application/javascript"
        )
        || TEXT_LIKE_EXTS
            .split_ascii_whitespace()
            .any(|e| e == safe_extension(name))
}

#[cfg(test)]
#[path = "attachments_tests.rs"]
mod tests;
