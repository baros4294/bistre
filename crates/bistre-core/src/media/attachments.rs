//! Native multimodal, PDF, Office (`.docx`/`.xlsx`/`.pptx`/`.odt`/`.ods`/`.odp`), audio, video,
//! and plain-text attachment ingestion, pure-Rust Office/PDF extraction, and provider Files API.
//!
//! All reads are size-bounded, UNC paths are rejected fail-closed, and blobs are stored
//! content-addressed under `<data_dir>/attachments/<blake3_hex>.<ext>` via atomic temp/sync/rename.

use std::collections::HashMap;
use std::io::Read as _;
use std::path::{Path, PathBuf};
use std::sync::{LazyLock, Mutex};
use std::time::Duration;

use crate::tool_spill::err_internal;
use base64::Engine as _;
use bistre_protocol::{
    AttachmentInput, BistreError, BistreResult, DiagnosticKey, ProviderDialect, StoredAttachment,
    lock_or_recover,
};
use serde_json::Value;
use uuid::Uuid;

pub use crate::attachment_upload::{
    AnthropicImageDelivery, UploadedAttachmentRefs, delete_remote_file, gemini_upload_file,
    prepare_anthropic_image_delivery, preupload_attachments_for_dialect, upload_provider_file_api,
};
use crate::net::is_windows_unc_path;
pub use crate::office_text::{extract_office_text, extract_pdf_text};
use crate::tokenizer::count_tokens_for_model;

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
const REMOTE_CACHE_VERSION: u32 = 1;
const MAX_REMOTE_CACHE_ENTRIES: usize = 1024;
const MAX_REMOTE_CACHE_DIRS: usize = 16;
const OFFICE_EXTS: &str = "docx dotx doc xlsx xls pptx ppt odt ods odp";
const TEXT_LIKE_EXTS: &str = "txt md markdown csv tsv json xml yaml yml toml html htm css js ts tsx jsx py rs dart go java kt c cpp h hpp sh ps1 sql log ini cfg";

#[derive(Debug, Clone)]
struct CachedRemoteRef {
    reference: String,
    expires_at_ms: u64,
}

#[derive(Debug, Clone)]
struct PersistedRemoteCache {
    version: u32,
    entries: HashMap<String, CachedRemoteRef>,
}

#[derive(Debug, Default)]
struct DirRemoteCache {
    hydrated: bool,
    entries: HashMap<String, CachedRemoteRef>,
}

static REMOTE_FILE_CACHE: LazyLock<Mutex<HashMap<PathBuf, DirRemoteCache>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

fn cache_dir_key(data_dir: &Path) -> PathBuf {
    std::fs::canonicalize(data_dir).unwrap_or_else(|_| data_dir.to_path_buf())
}

fn read_disk_remote_cache(data_dir: &Path, now: u64) -> HashMap<String, CachedRemoteRef> {
    let Ok(raw) =
        crate::off_worker::in_place(|| std::fs::read_to_string(cache_file_path(data_dir)))
    else {
        return HashMap::new();
    };
    let parsed = match serde_json::from_str::<Value>(&raw) {
        Ok(v) => v,
        Err(err) => {
            tracing::debug!(error = %err, "remote file cache parse failed; rebuilding");
            return HashMap::new();
        }
    };
    let Some(obj) = parsed.as_object() else {
        return HashMap::new();
    };
    let ver = obj.get("version").and_then(Value::as_u64);
    if ver != Some(u64::from(REMOTE_CACHE_VERSION)) {
        return HashMap::new();
    }
    let Some(entries) = obj.get("entries").and_then(Value::as_object) else {
        return HashMap::new();
    };
    let mut out = HashMap::new();
    for (k, v) in entries {
        if let Some(m) = v.as_object()
            && let Some(reference) = m.get("reference").and_then(Value::as_str)
            && let Some(expires_at_ms) = m.get("expires_at_ms").and_then(Value::as_u64)
            && expires_at_ms > now
        {
            out.insert(
                k.clone(),
                CachedRemoteRef {
                    reference: reference.to_owned(),
                    expires_at_ms,
                },
            );
        }
    }
    out
}

fn prune_remote_entries(entries: &mut HashMap<String, CachedRemoteRef>, now: u64) {
    entries.retain(|_, v| v.expires_at_ms > now);
    while entries.len() > MAX_REMOTE_CACHE_ENTRIES
        && let Some(k) = entries
            .iter()
            .min_by_key(|(_, v)| v.expires_at_ms)
            .map(|(k, _)| k.clone())
    {
        entries.remove(&k);
    }
}

fn ensure_dir_cache_hydrated(data_dir: &Path, now: u64) -> PathBuf {
    let dir_key = cache_dir_key(data_dir);
    if lock_or_recover(&REMOTE_FILE_CACHE, "remote_file_cache")
        .get(&dir_key)
        .is_some_and(|b| b.hydrated)
    {
        return dir_key;
    }
    let disk_entries = read_disk_remote_cache(data_dir, now);
    let mut cache = lock_or_recover(&REMOTE_FILE_CACHE, "remote_file_cache");
    if cache.len() >= MAX_REMOTE_CACHE_DIRS && !cache.contains_key(&dir_key) {
        cache.clear();
    }
    let bucket = cache.entry(dir_key.clone()).or_default();
    if !bucket.hydrated {
        for (k, v) in disk_entries {
            bucket.entries.entry(k).or_insert(v);
        }
        prune_remote_entries(&mut bucket.entries, now);
        bucket.hydrated = true;
    }
    dir_key
}

fn write_disk_remote_cache(data_dir: &Path, snapshot: &PersistedRemoteCache) {
    let path = cache_file_path(data_dir);
    if snapshot.entries.is_empty() {
        crate::off_worker::in_place(|| {
            crate::forensic_cleanup::remove_file_if_present(&path, "empty_remote_cache");
        });
        return;
    }
    let entries_map: serde_json::Map<String, Value> = snapshot
        .entries
        .iter()
        .map(|(k, v)| {
            (
                k.clone(),
                serde_json::json!({
                    "reference": v.reference,
                    "expires_at_ms": v.expires_at_ms,
                }),
            )
        })
        .collect();
    let doc = serde_json::json!({
        "version": snapshot.version,
        "entries": entries_map,
    });
    match serde_json::to_vec(&doc) {
        Ok(bytes) => crate::off_worker::in_place(|| {
            if let Err(err) = bistre_protocol::atomic_write_bytes_private(&path, &bytes) {
                tracing::debug!(error = %err, "write remote cache failed");
            }
        }),
        Err(err) => tracing::warn!(%err, "remote file cache not encoded; rebuilt from uploads"),
    }
}

fn mutate_dir_remote_cache(
    data_dir: &Path,
    now: u64,
    mutate: impl FnOnce(&mut HashMap<String, CachedRemoteRef>),
) {
    let dir_key = ensure_dir_cache_hydrated(data_dir, now);
    let snapshot = {
        let mut cache = lock_or_recover(&REMOTE_FILE_CACHE, "remote_file_cache");
        let bucket = cache.entry(dir_key).or_default();
        bucket.hydrated = true;
        mutate(&mut bucket.entries);
        prune_remote_entries(&mut bucket.entries, now);
        PersistedRemoteCache {
            version: REMOTE_CACHE_VERSION,
            entries: bucket.entries.clone(),
        }
    };
    write_disk_remote_cache(data_dir, &snapshot);
}

fn now_epoch_ms() -> u64 {
    u64::try_from(crate::turn_context::utc_now_unix_ms()).unwrap_or(0)
}

fn store_remote_cache_key_prefix(dialect: ProviderDialect, base: &str, api_key: &str) -> String {
    let hash = crate::replay_policy::blake3_short_hash(api_key);
    format!(
        "{}::{}::{hash}::",
        dialect.as_str(),
        base.trim_end_matches('/')
    )
}

/// Computes an API-key-isolated cache key so multi-key failover never leaks Key A's `file_uri`
/// or `file_id` under Key B (eliminating cross-key 403/404 errors).
pub fn remote_file_cache_key(
    dialect: ProviderDialect,
    base: &str,
    api_key: &str,
    blake3_hex: &str,
) -> String {
    format!(
        "{}{blake3_hex}",
        store_remote_cache_key_prefix(dialect, base, api_key)
    )
}

fn cache_file_path(data_dir: &Path) -> PathBuf {
    data_dir.join("remote_files_cache.json")
}

pub(crate) fn lookup_remote_cache(data_dir: &Path, key: &str) -> Option<String> {
    let now = now_epoch_ms();
    let dir_key = ensure_dir_cache_hydrated(data_dir, now);
    lock_or_recover(&REMOTE_FILE_CACHE, "remote_file_cache")
        .get(&dir_key)
        .and_then(|bucket| bucket.entries.get(key))
        .filter(|entry| entry.expires_at_ms > now)
        .map(|entry| entry.reference.clone())
}

pub(crate) fn store_remote_cache(data_dir: &Path, key: String, reference: String, ttl_ms: u64) {
    let now = now_epoch_ms();
    let entry = CachedRemoteRef {
        reference,
        expires_at_ms: now.saturating_add(ttl_ms),
    };
    mutate_dir_remote_cache(data_dir, now, |e| {
        e.insert(key, entry);
    });
}

/// Evicts cached remote file references for `(dialect, base, api_key)` (e.g. after expired 404).
pub fn evict_remote_file_cache(
    data_dir: Option<&Path>,
    dialect: ProviderDialect,
    base: &str,
    api_key: &str,
) {
    let now = now_epoch_ms();
    let prefix = store_remote_cache_key_prefix(dialect, base, api_key);
    if let Some(dir) = data_dir {
        mutate_dir_remote_cache(dir, now, |e| e.retain(|k, _| !k.starts_with(&prefix)));
    } else {
        for bucket in lock_or_recover(&REMOTE_FILE_CACHE, "remote_file_cache").values_mut() {
            bucket.entries.retain(|k, _| !k.starts_with(&prefix));
        }
    }
}

/// Removes all cached remote file references for `data_dir` in memory and on disk.
pub(crate) fn clear_remote_file_cache(data_dir: &Path) {
    lock_or_recover(&REMOTE_FILE_CACHE, "remote_file_cache").remove(&cache_dir_key(data_dir));
    crate::forensic_cleanup::remove_file_if_present(&cache_file_path(data_dir), "remote_cache");
}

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

fn safe_extension(file_name: &str) -> String {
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

fn is_pdf_document(mime: &str, name: &str) -> bool {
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

/// Parses `StoredAttachment` entries persisted inside a node's `provider_meta_json`.
pub fn parse_node_attachments(provider_meta_json: Option<&str>) -> Vec<StoredAttachment> {
    let Some(atts) = provider_meta_json.and_then(|raw| match serde_json::from_str::<Value>(raw) {
        Ok(val) => val.get("attachments").cloned(),
        Err(_) => None,
    }) else {
        return Vec::new();
    };
    match bistre_protocol::from_json_value::<Vec<StoredAttachment>>(&atts) {
        Ok(v) => v,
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

#[cfg(test)]
#[path = "attachments_tests.rs"]
mod tests;
