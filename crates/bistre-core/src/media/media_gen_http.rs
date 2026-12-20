//! Authenticated provider HTTP transport, `KeyRing` rotation, `ProviderAdvancedPrefs` request
//! builders, and media/STT helpers shared by `media_gen`, `media_fallback`, and `voice`.
//!
//! Enforces HTTPS-by-default (`A-029`) on every same-origin provider endpoint and routes
//! third-party media URLs strictly through credential-free `PublicWebTransport`.

use std::time::Duration;

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, ProviderDialect, ProviderProfile};
use bistre_storage::StorageHandle;
use reqwest::header::{CONTENT_TYPE, HeaderMap, HeaderValue};
use serde_json::Value;

use super::media_gen::{MEDIA_REQUEST_TIMEOUT, MediaTurn};
use crate::credentials::{KeyRing, apply_auth_header, is_key_failover_status};
use crate::custom_headers::CustomHeader;
use crate::media_wire::{GeneratedMedia, MAX_MEDIA_BYTES, MediaRef};
use crate::providers::AuthMode;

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

fn fail(key: DiagnosticKey, detail: impl Into<String>) -> BistreError {
    BistreError::with_detail(key, detail)
}

pub(super) fn is_official_openai_base(base: &str) -> bool {
    reqwest::Url::parse(base).is_ok_and(|u| {
        u.host_str()
            .is_some_and(|h| h.eq_ignore_ascii_case("api.openai.com"))
    })
}

/// Validates HTTPS policy, attaches validated custom headers, and applies `AuthMode`
/// (`Native`, `Bearer`, or send-time `Query`) without mutating persisted URLs.
pub(crate) fn build_media_url_and_headers(
    url: &str,
    cfg: &MediaHttpConfig,
    api_key: Option<&str>,
    headers: &mut HeaderMap,
) -> BistreResult<reqwest::Url> {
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
        reqwest::Url::parse(url).map_err(|_| fail(DiagnosticKey::InvalidInput, "provider_url"))?;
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
        if crate::net::is_loopback_url(base_url) {
            return Ok(vec![None]);
        }
        return Err(BistreError::new(DiagnosticKey::ProviderNotConfigured));
    }
    Ok(order.into_iter().map(Some).collect())
}

async fn parse_json_response(resp: reqwest::Response) -> BistreResult<Value> {
    let status = resp.status().as_u16();
    let bytes = read_bounded(resp).await?;
    if !(200..300).contains(&status) {
        let words = crate::finish::provider_reason(&String::from_utf8_lossy(&bytes));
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
    serde_json::from_slice(&bytes).map_err(|err| {
        tracing::debug!(%err, "media reply is not JSON");
        fail(
            DiagnosticKey::ProviderRequestFailed,
            "media_reply_unreadable",
        )
    })
}

/// One multipart/form-data POST to the provider with `KeyRing` failover and `ProviderAdvancedPrefs`.
pub(super) async fn send_multipart(
    turn: &MediaTurn<'_>,
    url: &str,
    content_type: &str,
    body: Vec<u8>,
    timeout: Duration,
) -> BistreResult<Value> {
    let cfg = MediaHttpConfig::load(turn.storage, turn.provider)?;
    let slots = key_attempt_slots(turn.keys, &turn.provider.base_url)?;
    let ct = HeaderValue::from_str(content_type)
        .map_err(|_| fail(DiagnosticKey::InvalidInput, "media_content_type_invalid"))?;
    for (idx, key) in slots.iter().enumerate() {
        let mut headers = HeaderMap::new();
        headers.insert(CONTENT_TYPE, ct.clone());
        let target = build_media_url_and_headers(url, &cfg, *key, &mut headers)?;
        let resp = turn
            .services
            .http
            .post(target)
            .headers(headers)
            .body(body.clone())
            .timeout(timeout)
            .send()
            .await
            .map_err(|err| {
                tracing::debug!(%err, "media multipart request failed to send");
                fail(DiagnosticKey::ProviderRequestFailed, "connect")
            })?;
        if is_key_failover_status(resp.status().as_u16()) && idx + 1 < slots.len() {
            continue;
        }
        return parse_json_response(resp).await;
    }
    Err(BistreError::new(DiagnosticKey::ProviderNotConfigured))
}

/// One JSON request to the provider (POST with a body, else GET) with `KeyRing` rotation.
pub(super) async fn send_json(
    turn: &MediaTurn<'_>,
    url: &str,
    body: Option<&Value>,
    timeout: Duration,
) -> BistreResult<Value> {
    let cfg = MediaHttpConfig::load(turn.storage, turn.provider)?;
    let slots = key_attempt_slots(turn.keys, &turn.provider.base_url)?;
    for (idx, key) in slots.iter().enumerate() {
        let mut headers = HeaderMap::new();
        let target = build_media_url_and_headers(url, &cfg, *key, &mut headers)?;
        let builder = match body {
            Some(b) => turn.services.http.post(target).json(b),
            None => turn.services.http.get(target),
        };
        let resp = builder
            .headers(headers)
            .timeout(timeout)
            .send()
            .await
            .map_err(|err| {
                tracing::debug!(%err, "media request failed to send");
                fail(DiagnosticKey::ProviderRequestFailed, "connect")
            })?;
        if is_key_failover_status(resp.status().as_u16()) && idx + 1 < slots.len() {
            continue;
        }
        return parse_json_response(resp).await;
    }
    Err(BistreError::new(DiagnosticKey::ProviderNotConfigured))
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

async fn fetch_same_origin_media(
    turn: &MediaTurn<'_>,
    cfg: &MediaHttpConfig,
    url: &str,
) -> BistreResult<(Vec<u8>, Option<String>)> {
    let slots = key_attempt_slots(turn.keys, &turn.provider.base_url)?;
    for (idx, key) in slots.iter().enumerate() {
        let mut headers = HeaderMap::new();
        let target = build_media_url_and_headers(url, cfg, *key, &mut headers)?;
        let resp = turn
            .services
            .http
            .get(target)
            .headers(headers)
            .timeout(MEDIA_REQUEST_TIMEOUT)
            .send()
            .await
            .map_err(|_| fail(DiagnosticKey::ProviderRequestFailed, "media_download"))?;
        let status = resp.status().as_u16();
        if is_key_failover_status(status) && idx + 1 < slots.len() {
            continue;
        }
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
        return Ok((read_bounded(resp).await?, served));
    }
    Err(BistreError::new(DiagnosticKey::ProviderNotConfigured))
}

/// Downloads generated media references (same-origin authenticated, third-party via SSRF guard).
pub(super) async fn download_all(
    turn: &MediaTurn<'_>,
    base: &str,
    refs: Vec<MediaRef>,
) -> BistreResult<Vec<GeneratedMedia>> {
    let cfg = MediaHttpConfig::load(turn.storage, turn.provider)?;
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
