//! Authenticated provider HTTP transport and media download helpers for [`super::media_gen`].
//!
//! Enforces HTTPS-by-default (`A-029`) on every same-origin provider endpoint and routes
//! third-party media URLs strictly through credential-free `PublicWebTransport`.

use std::time::Duration;

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};
use serde_json::Value;

use super::media_gen::{MEDIA_REQUEST_TIMEOUT, MediaTurn};
use crate::credentials::apply_auth_header;
use crate::media_wire::{GeneratedMedia, MAX_MEDIA_BYTES, MediaRef};

fn fail(key: DiagnosticKey, detail: impl Into<String>) -> BistreError {
    BistreError::with_detail(key, detail)
}

pub(super) fn is_official_openai_base(base: &str) -> bool {
    reqwest::Url::parse(base).is_ok_and(|u| {
        u.host_str()
            .is_some_and(|h| h.eq_ignore_ascii_case("api.openai.com"))
    })
}

pub(super) fn provider_headers(
    turn: &MediaTurn<'_>,
    key: &str,
    url: &str,
) -> BistreResult<reqwest::header::HeaderMap> {
    let allow = crate::provider_prefs::load_provider_advanced(turn.storage, &turn.provider.id)
        .allow_insecure_http;
    crate::privacy_policy::require_secure_provider_url(url, allow)?;
    let mut headers = reqwest::header::HeaderMap::new();
    apply_auth_header(turn.provider.dialect, key, &mut headers)?;
    Ok(headers)
}

async fn parse_json_response(resp: reqwest::Response) -> BistreResult<Value> {
    let status = resp.status().as_u16();
    let bytes = read_bounded(resp).await?;
    if !(200..300).contains(&status) {
        let words = crate::finish::provider_reason(&String::from_utf8_lossy(&bytes));
        let detail = match words {
            Some(w) => format!("media_http_{status};reason={w}"),
            None => format!("media_http_{status}"),
        };
        let detail = if matches!(status, 404 | 405) {
            format!("media_http_{status}")
        } else {
            detail
        };
        return Err(fail(DiagnosticKey::ProviderRequestFailed, detail));
    }
    serde_json::from_slice(&bytes).map_err(|err| {
        tracing::debug!(%err, "media reply is not JSON");
        fail(
            DiagnosticKey::ProviderRequestFailed,
            "media_reply_unreadable",
        )
    })
}

/// One multipart/form-data POST to the provider (used for official `OpenAI` `/images/edits`).
pub(super) async fn send_multipart(
    turn: &MediaTurn<'_>,
    key: &str,
    url: &str,
    content_type: &str,
    body: Vec<u8>,
    timeout: Duration,
) -> BistreResult<Value> {
    let mut headers = provider_headers(turn, key, url)?;
    let ct = reqwest::header::HeaderValue::from_str(content_type)
        .map_err(|_| fail(DiagnosticKey::InvalidInput, "media_content_type_invalid"))?;
    headers.insert(reqwest::header::CONTENT_TYPE, ct);
    let resp = turn
        .services
        .http
        .post(url)
        .headers(headers)
        .body(body)
        .timeout(timeout)
        .send()
        .await
        .map_err(|err| {
            tracing::debug!(%err, "media multipart request failed to send");
            fail(DiagnosticKey::ProviderRequestFailed, "connect")
        })?;
    parse_json_response(resp).await
}

/// One JSON request to the provider (POST with a body, else GET); a non-2xx status is an
/// error named `media_http_<status>` with the provider's own words.
pub(super) async fn send_json(
    turn: &MediaTurn<'_>,
    key: &str,
    url: &str,
    body: Option<&Value>,
    timeout: Duration,
) -> BistreResult<Value> {
    let http = &turn.services.http;
    let builder = match body {
        Some(b) => http.post(url).json(b),
        None => http.get(url),
    };
    let resp = builder
        .headers(provider_headers(turn, key, url)?)
        .timeout(timeout)
        .send()
        .await
        .map_err(|err| {
            tracing::debug!(%err, "media request failed to send");
            fail(DiagnosticKey::ProviderRequestFailed, "connect")
        })?;
    parse_json_response(resp).await
}

async fn read_bounded(resp: reqwest::Response) -> BistreResult<Vec<u8>> {
    crate::http_clients::read_body_capped(
        resp,
        MAX_MEDIA_BYTES,
        fail(DiagnosticKey::ProviderStreamInterrupted, "media_read"),
        fail(DiagnosticKey::InvalidInput, "media_too_large"),
    )
    .await
}

fn same_origin(a: &str, b: &str) -> bool {
    let origin = |u: &str| {
        let Ok(parsed) = reqwest::Url::parse(u) else {
            return None;
        };
        let host = parsed.host_str()?.to_ascii_lowercase();
        let port = parsed.port_or_known_default()?;
        Some((parsed.scheme().to_ascii_lowercase(), host, port))
    };
    origin(a).is_some_and(|o| Some(o) == origin(b))
}

/// Downloads generated media references (same-origin authenticated, third-party via SSRF guard).
pub(super) async fn download_all(
    turn: &MediaTurn<'_>,
    base: &str,
    key: &str,
    refs: Vec<MediaRef>,
) -> BistreResult<Vec<GeneratedMedia>> {
    let mut files = Vec::with_capacity(refs.len());
    let mut total = 0_usize;
    for r in refs {
        let file = match r {
            MediaRef::Inline(media) => media,
            MediaRef::Url { url, mime_type } => {
                let (bytes, served_type) = if same_origin(&url, base) {
                    let resp = turn
                        .services
                        .http
                        .get(&url)
                        .headers(provider_headers(turn, key, &url)?)
                        .timeout(MEDIA_REQUEST_TIMEOUT)
                        .send()
                        .await
                        .map_err(|_| {
                            fail(DiagnosticKey::ProviderRequestFailed, "media_download")
                        })?;
                    if !resp.status().is_success() {
                        return Err(fail(
                            DiagnosticKey::ProviderRequestFailed,
                            format!("media_download_http_{}", resp.status().as_u16()),
                        ));
                    }
                    let served = resp
                        .headers()
                        .get(reqwest::header::CONTENT_TYPE)
                        .and_then(|v| v.to_str().map_or(None, |s| Some(s.to_owned())));
                    (read_bounded(resp).await?, served)
                } else {
                    let fetched = turn.services.web.get(&url, MAX_MEDIA_BYTES).await?;
                    if fetched.truncated || !(200..300).contains(&fetched.status) {
                        return Err(fail(
                            DiagnosticKey::ProviderRequestFailed,
                            format!("media_download_http_{}", fetched.status),
                        ));
                    }
                    (fetched.body, Some(fetched.content_type))
                };
                let sniffed = crate::mime_sniff::sniff(&bytes).map(ToOwned::to_owned);
                let mime_type = sniffed
                    .or(mime_type)
                    .or(served_type.filter(|t| !t.starts_with("application/")))
                    .unwrap_or_else(|| "application/octet-stream".to_owned());
                GeneratedMedia { mime_type, bytes }
            }
        };
        total = total.saturating_add(file.bytes.len());
        if total > MAX_MEDIA_BYTES {
            return Err(fail(DiagnosticKey::InvalidInput, "media_too_large"));
        }
        files.push(file);
    }
    if files.is_empty() {
        return Err(fail(
            DiagnosticKey::ProviderRequestFailed,
            "media_reply_empty",
        ));
    }
    Ok(files)
}

fn allow_fallback_url(base: &str, allow_insecure_http: bool) -> bool {
    match crate::privacy_policy::require_secure_provider_url(base, allow_insecure_http) {
        Ok(()) => true,
        Err(err) => {
            tracing::warn!(
                key = err.key.as_key(),
                "audio fallback blocked by HTTPS policy"
            );
            false
        }
    }
}

/// Transcribes audio via an `OpenAI`-compatible `/audio/transcriptions` endpoint (`A-029`).
pub(super) async fn transcribe_openai_audio(
    client: &reqwest::Client,
    provider: &bistre_protocol::ProviderProfile,
    api_key: &str,
    att: &bistre_protocol::StoredAttachment,
    bytes: &[u8],
    allow_insecure_http: bool,
) -> Option<String> {
    let base = provider.dialect.api_root(&provider.base_url);
    if !allow_fallback_url(base, allow_insecure_http) {
        return None;
    }
    let url = format!("{}/audio/transcriptions", base.trim_end_matches('/'));
    let model = provider.default_model.trim();
    if model.is_empty() {
        return None;
    }
    let boundary = format!("bistre_stt_{}", uuid::Uuid::now_v7().simple());
    let mut body = Vec::with_capacity(bytes.len() + 512);
    body.extend_from_slice(format!("--{boundary}\r\n").as_bytes());
    body.extend_from_slice(
        format!(
            "Content-Disposition: form-data; name=\"model\"\r\n\r\n{model}\r\n--{boundary}\r\n"
        )
        .as_bytes(),
    );
    let safe_name: String = att
        .name
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-'))
        .take(64)
        .collect();
    let filename = if safe_name.is_empty() {
        "audio.mp3".to_owned()
    } else {
        safe_name
    };
    body.extend_from_slice(
        format!("Content-Disposition: form-data; name=\"file\"; filename=\"{filename}\"\r\n")
            .as_bytes(),
    );
    body.extend_from_slice(format!("Content-Type: {}\r\n\r\n", att.mime_type).as_bytes());
    body.extend_from_slice(bytes);
    body.extend_from_slice(format!("\r\n--{boundary}--\r\n").as_bytes());

    let mut headers = reqwest::header::HeaderMap::new();
    let ct = match reqwest::header::HeaderValue::from_str(&format!(
        "multipart/form-data; boundary={boundary}"
    )) {
        Ok(v) => v,
        Err(err) => {
            tracing::warn!(%err, "stt multipart content-type invalid");
            return None;
        }
    };
    headers.insert(reqwest::header::CONTENT_TYPE, ct);
    if !api_key.is_empty()
        && let Err(err) = apply_auth_header(provider.dialect, api_key, &mut headers)
    {
        tracing::warn!(key = err.key.as_key(), "stt auth header invalid");
        return None;
    }
    let resp = match client.post(&url).headers(headers).body(body).send().await {
        Ok(r) => r,
        Err(err) => {
            tracing::warn!(%err, "stt transcription request failed");
            return None;
        }
    };
    if !resp.status().is_success() {
        tracing::warn!(
            status = resp.status().as_u16(),
            "stt transcription rejected"
        );
        return None;
    }
    let val: Value = match resp.json().await {
        Ok(v) => v,
        Err(err) => {
            tracing::warn!(%err, "stt transcription response unreadable");
            return None;
        }
    };
    val.get("text")
        .and_then(Value::as_str)
        .map(ToOwned::to_owned)
}

/// Transcribes audio via a Google Gemini `:generateContent` endpoint (`A-029`).
pub(super) async fn transcribe_gemini_audio(
    client: &reqwest::Client,
    provider: &bistre_protocol::ProviderProfile,
    api_key: &str,
    att: &bistre_protocol::StoredAttachment,
    bytes: &[u8],
    allow_insecure_http: bool,
) -> Option<String> {
    use base64::Engine as _;
    let model = provider.default_model.trim();
    if model.is_empty() {
        return None;
    }
    let clean_model = model.strip_prefix("models/").unwrap_or(model);
    let base = provider.dialect.api_root(&provider.base_url);
    if !allow_fallback_url(base, allow_insecure_http) {
        return None;
    }
    let url = format!("{base}/v1beta/models/{clean_model}:generateContent");
    let b64 = base64::engine::general_purpose::STANDARD.encode(bytes);
    let payload = serde_json::json!({
        "contents": [{
            "role": "user",
            "parts": [
                { "inline_data": { "mime_type": att.mime_type, "data": b64 } },
                { "text": "Transcribe the spoken audio verbatim. Output only the transcript." }
            ]
        }]
    });
    let mut headers = reqwest::header::HeaderMap::new();
    headers.insert(
        reqwest::header::CONTENT_TYPE,
        reqwest::header::HeaderValue::from_static("application/json"),
    );
    if let Err(err) = apply_auth_header(
        bistre_protocol::ProviderDialect::GoogleGemini,
        api_key,
        &mut headers,
    ) {
        tracing::warn!(key = err.key.as_key(), "gemini audio fallback auth invalid");
        return None;
    }
    let resp = match client
        .post(&url)
        .headers(headers)
        .json(&payload)
        .send()
        .await
    {
        Ok(r) => r,
        Err(err) => {
            tracing::warn!(%err, "gemini audio fallback request failed");
            return None;
        }
    };
    if !resp.status().is_success() {
        tracing::warn!(
            status = resp.status().as_u16(),
            "gemini audio fallback rejected"
        );
        return None;
    }
    let val: Value = match resp.json().await {
        Ok(v) => v,
        Err(err) => {
            tracing::warn!(%err, "gemini audio fallback json unreadable");
            return None;
        }
    };
    crate::wire_parse::delta_of_frame(bistre_protocol::ProviderDialect::GoogleGemini, &val)
}
