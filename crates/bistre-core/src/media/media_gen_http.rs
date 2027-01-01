//! Authenticated provider HTTP transport, `KeyRing` rotation, `ProviderAdvancedPrefs` request
//! builders, and media/STT helpers shared by `media_gen`, `media_fallback`, and `voice`.
//!
//! Enforces HTTPS-by-default on every same-origin provider endpoint and routes
//! third-party media URLs strictly through credential-free `PublicWebTransport`.

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, ProviderDialect, ProviderProfile, StoredAttachment,
};
use bistre_storage::StorageHandle;
use serde::{Serialize, de::DeserializeOwned};

use bistre_platform::http_types::{CONTENT_TYPE, HeaderMap, HeaderValue};

use super::media_gen::{MEDIA_REQUEST_TIMEOUT, MediaTurn};
use crate::credentials::{KeyRing, apply_auth_header, is_key_failover_status};
use crate::custom_headers::CustomHeader;
use crate::media_wire::{GeneratedMedia, MAX_MEDIA_BYTES, MediaRef, extension_for};
use crate::providers::AuthMode;
use bistre_platform::http_clients::HttpResponse;
use bistre_protocol::url_parse::Url;

/// Validated transport preferences loaded from `ProviderAdvancedPrefs` and custom overrides.
#[derive(Debug, Clone)]
pub(crate) struct MediaHttpConfig {
    pub dialect: ProviderDialect,
    pub auth_mode: AuthMode,
    pub allow_insecure_http: bool,
    pub extra_headers: Vec<CustomHeader>,
}

impl MediaHttpConfig {
    /// Loads advanced provider settings and validated custom headers fail-closed.
    pub(crate) fn load(storage: &StorageHandle, provider: &ProviderProfile) -> BistreResult<Self> {
        let adv = crate::provider_prefs::load_provider_advanced(storage, &provider.id);
        let overrides = crate::provider_prefs::load_provider_overrides(storage, &provider.id)?;
        Ok(Self {
            dialect: adv.speaking(provider).dialect,
            auth_mode: adv.auth_mode,
            allow_insecure_http: adv.allow_insecure_http,
            extra_headers: overrides.headers,
        })
    }
}

pub(super) fn fail(key: DiagnosticKey, detail: impl Into<String>) -> BistreError {
    BistreError::with_detail(key, detail)
}

pub(super) fn is_official_openai_base(base: &str) -> bool {
    Url::parse(base).is_ok_and(|u| {
        u.host_str()
            .is_some_and(|h| h.eq_ignore_ascii_case("api.openai.com"))
    })
}

/// Validates HTTPS policy, attaches validated custom headers, and applies `AuthMode`
/// (`Native`, `Bearer`, or send-time `Query`) without mutating persisted URLs.
pub(crate) fn build_media_request(
    url: &str,
    cfg: &MediaHttpConfig,
    api_key: Option<&str>,
    headers: &mut HeaderMap,
) -> BistreResult<Url> {
    crate::privacy_policy::require_secure_provider_url(url, cfg.allow_insecure_http)?;
    for custom in &cfg.extra_headers {
        headers.insert(custom.name().clone(), custom.value().clone());
    }
    let clean_key = api_key.map(str::trim).filter(|k| !k.is_empty());
    match (cfg.auth_mode, clean_key) {
        (AuthMode::Native, Some(k)) => apply_auth_header(cfg.dialect, k, headers)?,
        (AuthMode::Bearer, Some(k)) => {
            apply_auth_header(ProviderDialect::CustomOpenAi, k, headers)?;
        }
        (AuthMode::Query, _) | (_, None) => {}
    }
    let mut parsed =
        Url::parse(url).map_err(|_| fail(DiagnosticKey::InvalidInput, "provider_url"))?;
    if let (AuthMode::Query, Some(k)) = (cfg.auth_mode, clean_key) {
        parsed.query_pairs_mut().append_pair("key", k);
    }
    Ok(parsed)
}

/// Returns rotated API keys for a paid host, or `[None]` for a keyless loopback host.
pub(crate) fn key_attempt_slots<'a>(
    keys: &'a KeyRing,
    base_url: &str,
) -> BistreResult<Vec<Option<&'a str>>> {
    let order = keys.rotation();
    if order.is_empty() {
        if bistre_platform::net::is_loopback_url(base_url) {
            return Ok(vec![None]);
        }
        return Err(BistreError::new(DiagnosticKey::ProviderNotConfigured));
    }
    Ok(order.into_iter().map(Some).collect())
}

async fn parse_json_response<Resp: DeserializeOwned>(
    resp: HttpResponse,
    timeout: Duration,
) -> BistreResult<Resp> {
    let status = resp.status().as_u16();
    let bytes = read_bounded(resp, timeout).await?;
    if !(200..300).contains(&status) {
        let words = crate::finish::provider_reason(&String::from_utf8_lossy(&bytes))
            .map(|r| crate::finish::sanitize_reason(&bistre_platform::diag_log::redact_secrets(&r)))
            .filter(|r| !r.is_empty());
        let detail = if matches!(status, 404 | 405) {
            format!("media_http_{status}")
        } else {
            match words {
                Some(w) => format!("media_http_{status};reason={w}"),
                None => format!("media_http_{status}"),
            }
        };
        return Err(fail(DiagnosticKey::ProviderRequestFailed, detail));
    }
    let text = std::str::from_utf8(&bytes).map_err(|err| {
        tracing::debug!(%err, "media reply is not UTF-8");
        fail(
            DiagnosticKey::ProviderRequestFailed,
            "media_reply_unreadable",
        )
    })?;
    serde_json::from_str(text).map_err(|err| {
        tracing::debug!(%err, "media reply is not JSON");
        fail(
            DiagnosticKey::ProviderRequestFailed,
            "media_reply_unreadable",
        )
    })
}

enum MediaReqBody<'a> {
    Get,
    Json(&'a [u8]),
    Multipart(HeaderValue, &'a [u8]),
}

async fn send_media_response(
    turn: &MediaTurn<'_>,
    cfg: &MediaHttpConfig,
    url: &str,
    body: MediaReqBody<'_>,
    timeout: Duration,
    err_tag: &'static str,
) -> BistreResult<HttpResponse> {
    let slots = key_attempt_slots(turn.keys, &turn.provider.base_url)?;
    for (idx, key) in slots.iter().enumerate() {
        let mut headers = HeaderMap::new();
        let target = build_media_request(url, cfg, *key, &mut headers)?;
        let builder = match &body {
            MediaReqBody::Get => turn.services.http.get(target),
            MediaReqBody::Json(payload) => {
                if !headers.contains_key(CONTENT_TYPE) {
                    headers.insert(CONTENT_TYPE, HeaderValue::from_static("application/json"));
                }
                turn.services.http.post(target).body(payload.to_vec())
            }
            MediaReqBody::Multipart(ct, bytes) => {
                headers.insert(CONTENT_TYPE, ct.clone());
                turn.services.http.post(target).body(bytes.to_vec())
            }
        };
        let resp = builder
            .headers(headers)
            .timeout(timeout)
            .send()
            .await
            .map_err(|err| {
                tracing::debug!(%err, "media request failed to send");
                fail(DiagnosticKey::ProviderRequestFailed, err_tag)
            })?;
        if is_key_failover_status(resp.status().as_u16()) && idx + 1 < slots.len() {
            continue;
        }
        return Ok(resp);
    }
    Err(BistreError::new(DiagnosticKey::ProviderNotConfigured))
}

async fn load_media_http_config(
    storage: &Arc<StorageHandle>,
    provider: &ProviderProfile,
) -> BistreResult<MediaHttpConfig> {
    let provider = provider.clone();
    crate::off_worker::off_worker(storage, move |store| {
        MediaHttpConfig::load(store, &provider)
    })
    .await
}

async fn send_media_request<Resp: DeserializeOwned>(
    turn: &MediaTurn<'_>,
    url: &str,
    body: MediaReqBody<'_>,
    timeout: Duration,
) -> BistreResult<Resp> {
    let cfg = load_media_http_config(turn.storage, turn.provider).await?;
    let resp = send_media_response(turn, &cfg, url, body, timeout, "connect").await?;
    parse_json_response(resp, timeout).await
}

/// One multipart/form-data POST to the provider with `KeyRing` failover and `ProviderAdvancedPrefs`.
pub(super) async fn send_multipart<Resp: DeserializeOwned>(
    turn: &MediaTurn<'_>,
    url: &str,
    content_type: &str,
    body: Vec<u8>,
    timeout: Duration,
) -> BistreResult<Resp> {
    let ct = HeaderValue::from_str(content_type)
        .map_err(|_| fail(DiagnosticKey::InvalidInput, "media_content_type_invalid"))?;
    send_media_request(turn, url, MediaReqBody::Multipart(ct, &body), timeout).await
}

/// One JSON POST request to the provider with `KeyRing` rotation.
pub(super) async fn send_json<Req: Serialize, Resp: DeserializeOwned>(
    turn: &MediaTurn<'_>,
    url: &str,
    body: &Req,
    timeout: Duration,
) -> BistreResult<Resp> {
    let payload =
        serde_json::to_vec(body).map_err(|_| fail(DiagnosticKey::InvalidInput, "json_encode"))?;
    send_media_request(turn, url, MediaReqBody::Json(&payload), timeout).await
}

/// One JSON GET request to the provider with `KeyRing` rotation.
pub(super) async fn send_get_json<Resp: DeserializeOwned>(
    turn: &MediaTurn<'_>,
    url: &str,
    timeout: Duration,
) -> BistreResult<Resp> {
    send_media_request(turn, url, MediaReqBody::Get, timeout).await
}

async fn read_bounded(resp: HttpResponse, timeout: Duration) -> BistreResult<Vec<u8>> {
    tokio::time::timeout(
        timeout,
        bistre_platform::http_clients::read_body_capped(
            resp,
            MAX_MEDIA_BYTES,
            fail(DiagnosticKey::ProviderStreamInterrupted, "media_read"),
            fail(DiagnosticKey::InvalidInput, "media_too_large"),
        ),
    )
    .await
    .map_err(|_| {
        fail(
            DiagnosticKey::ProviderStreamInterrupted,
            "media_read_timeout",
        )
    })?
}

fn same_origin(a: &str, b: &str) -> bool {
    let origin = |u: &str| {
        let Ok(parsed) = Url::parse(u) else {
            return None;
        };
        let host = parsed.host_str()?.to_ascii_lowercase();
        let port = parsed.port_or_known_default()?;
        Some((parsed.scheme().to_ascii_lowercase(), host, port))
    };
    origin(a).is_some_and(|o| Some(o) == origin(b))
}

async fn fetch_same_origin_media(
    turn: &MediaTurn<'_>,
    cfg: &MediaHttpConfig,
    url: &str,
) -> BistreResult<(Vec<u8>, Option<String>)> {
    let resp = send_media_response(
        turn,
        cfg,
        url,
        MediaReqBody::Get,
        MEDIA_REQUEST_TIMEOUT,
        "media_download",
    )
    .await?;
    let status = resp.status().as_u16();
    if !resp.status().is_success() {
        return Err(fail(
            DiagnosticKey::ProviderRequestFailed,
            format!("media_download_http_{status}"),
        ));
    }
    let served = resp
        .headers()
        .get(CONTENT_TYPE)
        .and_then(|v| v.to_str().map_or(None, |s| Some(s.to_owned())));
    Ok((read_bounded(resp, MEDIA_REQUEST_TIMEOUT).await?, served))
}

/// Downloads generated media references (same-origin authenticated, third-party via SSRF guard).
pub(super) async fn download_all(
    turn: &MediaTurn<'_>,
    base: &str,
    refs: Vec<MediaRef>,
) -> BistreResult<Vec<GeneratedMedia>> {
    let cfg = load_media_http_config(turn.storage, turn.provider).await?;
    let mut files = Vec::with_capacity(refs.len());
    let mut total = 0_usize;
    for r in refs {
        let file = match r {
            MediaRef::Inline(media) => media,
            MediaRef::Url { url, mime_type } => {
                let (bytes, served_type) = if same_origin(&url, base) {
                    fetch_same_origin_media(turn, &cfg, &url).await?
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

pub(super) fn store_generated_tracked(
    data_dir: &Path,
    media: Vec<GeneratedMedia>,
) -> BistreResult<(Vec<StoredAttachment>, Vec<PathBuf>)> {
    let mut stored = Vec::with_capacity(media.len());
    let mut created_paths = Vec::new();
    for m in media {
        let blake3_hex = blake3::hash(&m.bytes).to_hex().to_string();
        let name = format!(
            "{}.{}",
            blake3_hex.get(..12).unwrap_or_default(),
            extension_for(&m.mime_type)
        );
        match crate::attachments::store_attachment_bytes_hashed(
            data_dir,
            name,
            m.mime_type,
            &m.bytes,
            blake3_hex,
        ) {
            Ok(blob) => {
                if let Some(path) = blob.created_path {
                    created_paths.push(path);
                }
                stored.push(blob.attachment);
            }
            Err(err) => {
                for path in created_paths {
                    crate::forensic_cleanup::remove_file_if_present(&path, "media_gen_orphan");
                }
                return Err(err);
            }
        }
    }
    Ok((stored, created_paths))
}

/// Stores generated files as attachments named by their content hash.
pub(crate) fn store_generated(
    data_dir: &Path,
    media: Vec<GeneratedMedia>,
) -> BistreResult<Vec<StoredAttachment>> {
    store_generated_tracked(data_dir, media).map(|(atts, _)| atts)
}

pub(super) async fn cleanup_created_blobs(paths: Vec<PathBuf>) {
    if paths.is_empty() {
        return;
    }
    if let Err(err) = crate::off_worker::blocking(move || {
        for path in paths {
            crate::forensic_cleanup::remove_file_if_present(&path, "media_gen_orphan");
        }
        Ok(())
    })
    .await
    {
        tracing::warn!(key = err.key.as_key(), "media orphan cleanup task failed");
    }
}
