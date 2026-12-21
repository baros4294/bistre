//! Multipart HTTP payload and header builders for provider Files API attachment uploads.

use std::path::Path;

use bistre_protocol::{ProviderDialect, StoredAttachment};
use reqwest::header::{CONTENT_TYPE, HeaderMap, HeaderValue};
use serde_json::json;
use uuid::Uuid;

use crate::attachments::{MAX_ATTACHMENT_BYTES, read_attachment_bytes};
use crate::credentials::apply_auth_header;

pub(crate) fn read_attachment_bytes_capped(
    data_dir: &Path,
    att: &StoredAttachment,
) -> Option<Vec<u8>> {
    crate::off_worker::in_place(|| {
        read_attachment_bytes(
            data_dir,
            att,
            usize::try_from(MAX_ATTACHMENT_BYTES).unwrap_or(usize::MAX),
        )
    })
}

fn build_multipart_headers(
    dialect: ProviderDialect,
    api_key: &str,
    content_type: &str,
    label: &str,
) -> Option<HeaderMap> {
    let mut headers = HeaderMap::new();
    let ct = match HeaderValue::from_str(content_type) {
        Ok(v) => v,
        Err(err) => {
            tracing::warn!(%err, label, "upload header invalid; falling back");
            return None;
        }
    };
    headers.insert(CONTENT_TYPE, ct);
    if dialect == ProviderDialect::Anthropic {
        headers.insert(
            "anthropic-version",
            HeaderValue::from_static(bistre_protocol::dialect::ANTHROPIC_API_VERSION),
        );
        headers.insert(
            "anthropic-beta",
            HeaderValue::from_static(bistre_protocol::dialect::ANTHROPIC_BETA_FILES),
        );
    }
    if let Err(err) = apply_auth_header(dialect, api_key, &mut headers) {
        tracing::warn!(key = err.key.as_key(), label, "upload auth header invalid");
        return None;
    }
    Some(headers)
}

/// Builds a Gemini Files API `multipart/related` payload and authenticated headers.
pub(crate) fn build_gemini_multipart_upload(
    data_dir: &Path,
    att: &StoredAttachment,
    api_key: &str,
) -> Option<(HeaderMap, Vec<u8>)> {
    let bytes = read_attachment_bytes_capped(data_dir, att)?;
    let boundary = format!("bistre_boundary_{}", Uuid::now_v7().simple());
    let metadata_json = json!({
        "file": {
            "display_name": att.name,
            "mime_type": att.mime_type,
        }
    })
    .to_string();
    let mut body = Vec::with_capacity(bytes.len() + metadata_json.len() + 256);
    body.extend_from_slice(format!("--{boundary}\r\n").as_bytes());
    body.extend_from_slice(b"Content-Type: application/json; charset=UTF-8\r\n\r\n");
    body.extend_from_slice(metadata_json.as_bytes());
    body.extend_from_slice(format!("\r\n--{boundary}\r\n").as_bytes());
    body.extend_from_slice(format!("Content-Type: {}\r\n\r\n", att.mime_type).as_bytes());
    body.extend_from_slice(&bytes);
    body.extend_from_slice(format!("\r\n--{boundary}--\r\n").as_bytes());
    let ct = format!("multipart/related; boundary={boundary}");
    let headers = build_multipart_headers(ProviderDialect::GoogleGemini, api_key, &ct, "gemini")?;
    Some((headers, body))
}

/// Builds an `OpenAI`/Anthropic Files API `multipart/form-data` payload and authenticated headers.
pub(crate) fn build_provider_files_multipart_upload(
    dialect: ProviderDialect,
    data_dir: &Path,
    att: &StoredAttachment,
    api_key: &str,
) -> Option<(HeaderMap, Vec<u8>)> {
    let bytes = read_attachment_bytes_capped(data_dir, att)?;
    let boundary = format!("bistre_form_{}", Uuid::now_v7().simple());
    let safe_name = att.name.replace(['"', '\r', '\n'], "_");
    let mut body = Vec::with_capacity(bytes.len() + 512);
    if dialect == ProviderDialect::OpenAi {
        body.extend_from_slice(format!("--{boundary}\r\n").as_bytes());
        body.extend_from_slice(
            b"Content-Disposition: form-data; name=\"purpose\"\r\n\r\nuser_data\r\n",
        );
    }
    body.extend_from_slice(format!("--{boundary}\r\n").as_bytes());
    body.extend_from_slice(
        format!(
            "Content-Disposition: form-data; name=\"file\"; filename=\"{safe_name}\"\r\nContent-Type: {}\r\n\r\n",
            att.mime_type
        )
        .as_bytes(),
    );
    body.extend_from_slice(&bytes);
    body.extend_from_slice(format!("\r\n--{boundary}--\r\n").as_bytes());
    let ct = format!("multipart/form-data; boundary={boundary}");
    let headers = build_multipart_headers(dialect, api_key, &ct, "files api")?;
    Some((headers, body))
}
