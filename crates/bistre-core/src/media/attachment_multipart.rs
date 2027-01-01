//! Multipart HTTP payload builders, upload transport, and Gemini activation polling for
//! provider Files API attachment uploads.

use bistre_protocol::ThinDeserialize;
use std::path::Path;
use std::time::{Duration, Instant};

use bistre_protocol::{ProviderDialect, StoredAttachment};
use serde::Serialize;
use serde::de::DeserializeOwned;

use bistre_platform::http_types::{CONTENT_TYPE, HeaderMap, HeaderValue};
use uuid::Uuid;

use crate::attachments::{GEMINI_POLL_MAX_WAIT, MAX_ATTACHMENT_BYTES, read_attachment_bytes};
use crate::credentials::apply_auth_header;

const FILES_API_REQUEST_TIMEOUT: Duration = Duration::from_secs(60);
const FILES_API_POLL_TIMEOUT: Duration = Duration::from_secs(15);

#[derive(Serialize)]
struct GeminiUploadMeta<'a> {
    file: GeminiUploadMetaFile<'a>,
}

#[derive(Serialize)]
struct GeminiUploadMetaFile<'a> {
    display_name: &'a str,
    mime_type: &'a str,
}

#[derive(ThinDeserialize)]
struct GeminiFileFields {
    uri: Option<String>,
    state: Option<String>,
    name: Option<String>,
}

#[derive(ThinDeserialize)]
pub(crate) struct GeminiFileResponse {
    file: Option<GeminiFileFields>,
    uri: Option<String>,
    state: Option<String>,
    name: Option<String>,
}

impl GeminiFileResponse {
    pub(crate) fn uri(&self) -> Option<&str> {
        self.file
            .as_ref()
            .and_then(|f| f.uri.as_deref())
            .or(self.uri.as_deref())
    }

    pub(crate) fn state(&self) -> Option<&str> {
        self.file
            .as_ref()
            .and_then(|f| f.state.as_deref())
            .or(self.state.as_deref())
    }

    pub(crate) fn name(&self) -> Option<&str> {
        self.file
            .as_ref()
            .and_then(|f| f.name.as_deref())
            .or(self.name.as_deref())
    }
}

#[derive(ThinDeserialize)]
pub(crate) struct ProviderFileIdResponse {
    pub(crate) id: Option<String>,
}

pub(crate) fn read_attachment_bytes_capped(
    data_dir: &Path,
    att: &StoredAttachment,
) -> Option<Vec<u8>> {
    read_attachment_bytes(
        data_dir,
        att,
        usize::try_from(MAX_ATTACHMENT_BYTES).unwrap_or(usize::MAX),
    )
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

/// Builds a Gemini Files API `multipart/related` payload and authenticated headers,
/// reading attachment bytes on Tokio's blocking pool.
pub(crate) async fn build_gemini_multipart_upload(
    data_dir: &Path,
    att: &StoredAttachment,
    api_key: &str,
) -> Option<(HeaderMap, Vec<u8>)> {
    let boundary = format!("bistre_boundary_{}", Uuid::now_v7().simple());
    let ct = format!("multipart/related; boundary={boundary}");
    let headers = build_multipart_headers(ProviderDialect::GoogleGemini, api_key, &ct, "gemini")?;
    let dir = data_dir.to_path_buf();
    let att_owned = att.clone();
    let body = match crate::off_worker::blocking(move || {
        let Some(bytes) = read_attachment_bytes_capped(&dir, &att_owned) else {
            return Ok(None);
        };
        let Ok(metadata_json) = serde_json::to_string(&GeminiUploadMeta {
            file: GeminiUploadMetaFile {
                display_name: &att_owned.name,
                mime_type: &att_owned.mime_type,
            },
        }) else {
            return Ok(None);
        };
        let mut body = Vec::with_capacity(bytes.len() + metadata_json.len() + 256);
        body.extend_from_slice(format!("--{boundary}\r\n").as_bytes());
        body.extend_from_slice(b"Content-Type: application/json; charset=UTF-8\r\n\r\n");
        body.extend_from_slice(metadata_json.as_bytes());
        body.extend_from_slice(format!("\r\n--{boundary}\r\n").as_bytes());
        body.extend_from_slice(format!("Content-Type: {}\r\n\r\n", att_owned.mime_type).as_bytes());
        body.extend_from_slice(&bytes);
        body.extend_from_slice(format!("\r\n--{boundary}--\r\n").as_bytes());
        Ok(Some(body))
    })
    .await
    {
        Ok(Some(body)) => body,
        Ok(None) => return None,
        Err(err) => {
            tracing::warn!(key = err.key.as_key(), "gemini multipart build task failed");
            return None;
        }
    };
    Some((headers, body))
}

/// Builds an `OpenAI`/Anthropic Files API `multipart/form-data` payload and authenticated
/// headers, reading attachment bytes on Tokio's blocking pool.
pub(crate) async fn build_provider_files_multipart_upload(
    dialect: ProviderDialect,
    data_dir: &Path,
    att: &StoredAttachment,
    api_key: &str,
) -> Option<(HeaderMap, Vec<u8>)> {
    let boundary = format!("bistre_form_{}", Uuid::now_v7().simple());
    let ct = format!("multipart/form-data; boundary={boundary}");
    let headers = build_multipart_headers(dialect, api_key, &ct, "files api")?;
    let dir = data_dir.to_path_buf();
    let att_owned = att.clone();
    let body = match crate::off_worker::blocking(move || {
        let Some(bytes) = read_attachment_bytes_capped(&dir, &att_owned) else {
            return Ok(None);
        };
        let safe_name = att_owned.name.replace(['"', '\r', '\n'], "_");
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
                att_owned.mime_type
            )
            .as_bytes(),
        );
        body.extend_from_slice(&bytes);
        body.extend_from_slice(format!("\r\n--{boundary}--\r\n").as_bytes());
        Ok(Some(body))
    })
    .await
    {
        Ok(Some(body)) => body,
        Ok(None) => return None,
        Err(err) => {
            tracing::warn!(
                key = err.key.as_key(),
                "files api multipart build task failed"
            );
            return None;
        }
    };
    Some((headers, body))
}

pub(crate) async fn post_multipart_json<T: DeserializeOwned>(
    client: &bistre_platform::http_clients::HttpClient,
    url: &str,
    headers: HeaderMap,
    body: Vec<u8>,
    label: &str,
) -> Option<T> {
    let resp = match client
        .post(url)
        .headers(headers)
        .body(body)
        .timeout(FILES_API_REQUEST_TIMEOUT)
        .send()
        .await
    {
        Ok(r) if r.status().is_success() => r,
        Ok(r) => {
            tracing::warn!(
                status = r.status().as_u16(),
                label,
                "files api upload failed"
            );
            return None;
        }
        Err(err) => {
            tracing::warn!(%err, label, "files api upload not sent");
            return None;
        }
    };
    let read_res = match tokio::time::timeout(
        FILES_API_REQUEST_TIMEOUT,
        bistre_platform::http_clients::read_body_capped(
            resp,
            4 * 1024 * 1024,
            crate::tool_spill::err_provider("files_api_read"),
            crate::tool_spill::err_provider("files_api_too_large"),
        ),
    )
    .await
    {
        Ok(res) => res,
        Err(_) => Err(crate::tool_spill::err_provider("files_api_timeout")),
    };
    let bytes = crate::events::ok_or_log(read_res, |err| {
        tracing::warn!(%err, label, "files api reply unreadable");
    })?;
    let text = crate::events::ok_or_log(std::str::from_utf8(&bytes), |err| {
        tracing::warn!(%err, label, "files api reply unreadable");
    })?;
    crate::events::ok_or_log(serde_json::from_str::<T>(text), |err| {
        tracing::warn!(%err, label, "files api reply unreadable");
    })
}

pub(crate) async fn poll_gemini_file_active(
    client: &bistre_platform::http_clients::HttpClient,
    clean_base: &str,
    api_key: &str,
    file_name: &str,
) -> bool {
    let poll_url = format!("{clean_base}/v1beta/{}", file_name.trim_start_matches('/'));
    let deadline = Instant::now() + GEMINI_POLL_MAX_WAIT;
    let mut delay = Duration::from_millis(250);
    while Instant::now() < deadline {
        tokio::time::sleep(delay).await;
        let mut headers = HeaderMap::new();
        if apply_auth_header(ProviderDialect::GoogleGemini, api_key, &mut headers).is_err() {
            return false;
        }
        let Ok(resp) = client
            .get(&poll_url)
            .headers(headers)
            .timeout(FILES_API_POLL_TIMEOUT)
            .send()
            .await
        else {
            return false;
        };
        if !resp.status().is_success() {
            return false;
        }
        let Ok(Ok(bytes)) = tokio::time::timeout(
            FILES_API_POLL_TIMEOUT,
            bistre_platform::http_clients::read_body_capped(
                resp,
                1024 * 1024,
                crate::tool_spill::err_provider("files_api_read"),
                crate::tool_spill::err_provider("files_api_too_large"),
            ),
        )
        .await
        else {
            return false;
        };
        let Ok(text) = std::str::from_utf8(&bytes) else {
            return false;
        };
        let Ok(val) = serde_json::from_str::<GeminiFileResponse>(text) else {
            return false;
        };
        let state = val.state().unwrap_or("ACTIVE");
        if state.eq_ignore_ascii_case("ACTIVE") {
            return true;
        }
        if state.eq_ignore_ascii_case("FAILED") {
            return false;
        }
        delay = (delay * 2).min(Duration::from_secs(2));
    }
    false
}
