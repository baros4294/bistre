//! Single HTTP dispatch path with key failover, HTTP 400 heal ladder, dialect downgrade,
//! and model-catalog control-plane requests.

use std::collections::HashMap;
use std::hash::BuildHasher;
use std::time::{Duration, Instant, SystemTime};

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, ProviderDialect, ProviderModelInfo, ProviderProfile,
};

use super::wire_prep::LazyFallbackBuilder;
use crate::credentials::{KeyRing, is_key_failover_status};
use crate::error_policy::{
    FailureKind, HealEvent, MAX_ERROR_BODY_SCAN_BYTES, MAX_HTTP_400_HEALS, classify_http_failure,
    failure_error, log_http_status_error, parse_retry_hint, should_fallback_wire,
    try_apply_wire_heal_step, try_heal_header_error,
};
use crate::privacy_policy::{AuthMode, WireRequest};
use crate::tool_spill::{err_invalid, err_provider};
use crate::wire_parse::parse_models_payload_str;
use bistre_platform::http_clients::{HttpClient, HttpRequestBuilder, HttpResponse};
use bistre_platform::http_types::{ACCEPT, CONTENT_TYPE, HeaderMap, HeaderValue, Method};

/// Per-request timeout for non-streaming provider control-plane calls (such as `/models`).
const CONTROL_PLANE_TIMEOUT: Duration = Duration::from_secs(30);
/// Upper bound for reading an HTTP error response body during dispatch.
const ERROR_BODY_READ_TIMEOUT: Duration = Duration::from_secs(15);

pub(super) struct HttpFailureCapture {
    #[cfg(any(test, feature = "replay-harness"))]
    pub(super) dialect: ProviderDialect,
    #[cfg(any(test, feature = "replay-harness"))]
    pub(super) status: u16,
    #[cfg(any(test, feature = "replay-harness"))]
    pub(super) headers: HeaderMap,
    #[cfg(any(test, feature = "replay-harness"))]
    pub(super) body: String,
    pub(super) err: BistreError,
}

pub(super) enum DispatchFailure {
    Http(Box<HttpFailureCapture>),
    Other(BistreError),
}

impl DispatchFailure {
    pub(super) fn error(&self) -> &BistreError {
        match self {
            Self::Http(cap) => &cap.err,
            Self::Other(err) => err,
        }
    }

    pub(super) fn into_error(self) -> BistreError {
        match self {
            Self::Http(cap) => cap.err,
            Self::Other(err) => err,
        }
    }
}

pub(super) struct DispatchContext<'a, 'o, S> {
    pub(super) client: &'a HttpClient,
    pub(super) keys: &'a KeyRing,
    pub(super) request_timeout: Option<Duration>,
    pub(super) notices: &'a mut Vec<(DiagnosticKey, String)>,
    pub(super) applied_heals: &'a mut Vec<HealEvent>,
    pub(super) allow_heal_and_fallback: bool,
    pub(super) extracted_files: &'a HashMap<String, String, S>,
    pub(super) started_at_out: &'a mut Option<Instant>,
    pub(super) fallback_builder: Option<LazyFallbackBuilder<'a, 'o>>,
}

struct RetryLoopState {
    key_idx: usize,
    heal_cursor: usize,
    heals: usize,
    pending_speculative_heals: Vec<HealEvent>,
}

impl RetryLoopState {
    const fn new() -> Self {
        Self {
            key_idx: 0,
            heal_cursor: 0,
            heals: 0,
            pending_speculative_heals: Vec::new(),
        }
    }
}

async fn read_error_body(mut resp: HttpResponse) -> String {
    let mut buf = Vec::new();
    let _timed_out = tokio::time::timeout(ERROR_BODY_READ_TIMEOUT, async {
        while buf.len() < MAX_ERROR_BODY_SCAN_BYTES {
            match resp.chunk().await {
                Ok(Some(chunk)) => {
                    let remaining = MAX_ERROR_BODY_SCAN_BYTES - buf.len();
                    let take = chunk.len().min(remaining);
                    if let Some(slice) = chunk.get(..take) {
                        buf.extend_from_slice(slice);
                    }
                }
                Ok(None) | Err(_) => break,
            }
        }
    })
    .await
    .is_err();
    String::from_utf8_lossy(&buf).into_owned()
}

fn contains_ascii_case_insensitive(haystack: &str, needle: &[u8]) -> bool {
    haystack
        .as_bytes()
        .windows(needle.len())
        .any(|w| w.eq_ignore_ascii_case(needle))
}

fn check_captive_portal(resp: &HttpResponse) -> BistreResult<()> {
    if resp.status().is_success()
        && let Some(val) = resp.headers().get(CONTENT_TYPE)
        && let Ok(ct) = val.to_str()
        && contains_ascii_case_insensitive(ct, b"text/html")
    {
        return Err(BistreError::new(DiagnosticKey::NetworkCaptivePortal));
    }
    Ok(())
}

/// Builds one authenticated [`HttpRequestBuilder`] without mutating `wire.url`.
pub(crate) fn build_attempt_request(
    client: &HttpClient,
    wire: &WireRequest,
    key: Option<&str>,
) -> BistreResult<HttpRequestBuilder> {
    crate::privacy_policy::require_secure_provider_url(&wire.url, wire.allow_insecure_http)?;
    crate::request_body::validate_protocol_version_headers(&wire.headers)?;
    let mut headers = wire.headers.clone();
    match (wire.auth, key) {
        (AuthMode::Native, Some(key)) => {
            crate::credentials::apply_auth_header(wire.dialect, key, &mut headers)?;
        }
        (AuthMode::Bearer, Some(key)) => {
            crate::credentials::apply_auth_header(
                ProviderDialect::CustomOpenAi,
                key,
                &mut headers,
            )?;
        }
        (AuthMode::Query, _) | (_, None) => {}
    }
    let mut url = bistre_protocol::url_parse::Url::parse(&wire.url)
        .map_err(|_| err_invalid("provider_url"))?;
    if let (AuthMode::Query, Some(key)) = (wire.auth, key) {
        url.query_pairs_mut().append_pair("key", key);
    }
    let mut req = client.request(wire.method, url);
    if let Some(body) = &wire.body {
        let payload = body.to_json_vec().map_err(|_| err_invalid("json_encode"))?;
        if !headers.contains_key(CONTENT_TYPE) {
            headers.insert(CONTENT_TYPE, HeaderValue::from_static("application/json"));
        }
        req = req.body(payload);
    }
    Ok(req.headers(headers))
}

/// The single provider dispatch path: key rotation + failover, surgical heal ladder, downgrade,
/// and typed failures carrying server retry hints.
pub(super) async fn dispatch(
    client: &HttpClient,
    wire: WireRequest,
    keys: &KeyRing,
    notices: &mut Vec<(DiagnosticKey, String)>,
) -> BistreResult<HttpResponse> {
    let mut applied_heals = Vec::new();
    let extracted_files = HashMap::new();
    let mut started_at = None;
    let mut ctx = DispatchContext {
        client,
        keys,
        request_timeout: Some(CONTROL_PLANE_TIMEOUT),
        notices,
        applied_heals: &mut applied_heals,
        allow_heal_and_fallback: true,
        extracted_files: &extracted_files,
        started_at_out: &mut started_at,
        fallback_builder: None,
    };
    dispatch_with_context(wire, &mut ctx)
        .await
        .map(|(resp, _)| resp)
        .map_err(DispatchFailure::into_error)
}

async fn handle_http_error_response<S: BuildHasher>(
    resp: HttpResponse,
    wire: &mut WireRequest,
    ctx: &mut DispatchContext<'_, '_, S>,
    loop_state: &mut RetryLoopState,
) -> Result<(), DispatchFailure> {
    let status = resp.status().as_u16();
    let resp_headers = resp.headers().clone();
    let body_text = read_error_body(resp).await;
    let kind = classify_http_failure(status, &body_text);
    log_http_status_error(wire, status, kind, &body_text);

    let can_heal = ctx.allow_heal_and_fallback
        && matches!(status, 400 | 422)
        && kind == FailureKind::BadRequest
        && loop_state.heals < MAX_HTTP_400_HEALS;
    if can_heal && try_heal_header_error(wire, &body_text, ctx.applied_heals) {
        loop_state.heals += 1;
        return Ok(());
    }
    if can_heal
        && try_apply_wire_heal_step(
            wire,
            &mut loop_state.heal_cursor,
            &body_text,
            ctx.extracted_files,
            ctx.applied_heals,
            &mut loop_state.pending_speculative_heals,
            ctx.notices,
        )
    {
        loop_state.heals += 1;
        return Ok(());
    }
    if ctx.allow_heal_and_fallback
        && should_fallback_wire(wire.dialect, status, &body_text)
        && let Some(builder) = ctx.fallback_builder.take()
        && let Some(fallback) = builder.build().await.map_err(DispatchFailure::Other)?
    {
        apply_wire_fallback(wire, fallback, status, ctx.applied_heals, loop_state);
        return Ok(());
    }
    let err = failure_error(
        kind,
        status,
        parse_retry_hint(&resp_headers, &body_text, SystemTime::now()),
        crate::finish::provider_reason(&body_text).as_deref(),
    );
    Err(DispatchFailure::Http(Box::new(HttpFailureCapture {
        #[cfg(any(test, feature = "replay-harness"))]
        dialect: wire.dialect,
        #[cfg(any(test, feature = "replay-harness"))]
        status,
        #[cfg(any(test, feature = "replay-harness"))]
        headers: resp_headers,
        #[cfg(any(test, feature = "replay-harness"))]
        body: body_text,
        err,
    })))
}

fn apply_wire_fallback(
    wire: &mut WireRequest,
    fallback: WireRequest,
    status: u16,
    applied_heals: &mut Vec<HealEvent>,
    loop_state: &mut RetryLoopState,
) {
    loop_state.pending_speculative_heals.clear();
    if wire.dialect == ProviderDialect::GoogleGemini {
        applied_heals.push(HealEvent::FallbackGeminiGenerateContent);
    }
    bistre_platform::diag_log::record(
        "info",
        "http",
        &format!(
            "fallback from={} to={} after status={status}",
            bistre_platform::diag_log::sanitize_url(&wire.url),
            bistre_platform::diag_log::sanitize_url(&fallback.url)
        ),
    );
    *wire = fallback;
    loop_state.heal_cursor = 0;
    loop_state.heals = 0;
}

pub(super) async fn dispatch_with_context<S: BuildHasher>(
    mut wire: WireRequest,
    ctx: &mut DispatchContext<'_, '_, S>,
) -> Result<(HttpResponse, WireRequest), DispatchFailure> {
    let order = ctx.keys.rotation();
    let mut loop_state = RetryLoopState::new();
    loop {
        // Reset TTFT clock right before every actual outbound attempt so failed retries,
        // heals, failovers, and downgrades never inflate TTFT or elapsed_ms.
        *ctx.started_at_out = Some(Instant::now());
        let mut req =
            build_attempt_request(ctx.client, &wire, order.get(loop_state.key_idx).copied())
                .map_err(DispatchFailure::Other)?;
        if let Some(limit) = ctx.request_timeout {
            req = req.timeout(limit);
        }
        let resp = req.send().await.map_err(|err| {
            bistre_platform::diag_log::record(
                "warn",
                "http",
                &format!(
                    "connect failed dialect={} url={} err={err}",
                    wire.dialect.as_str(),
                    bistre_platform::diag_log::sanitize_url(&wire.url)
                ),
            );
            DispatchFailure::Other(err_provider("connect"))
        })?;
        let status = resp.status().as_u16();
        if resp.status().is_success() {
            check_captive_portal(&resp).map_err(DispatchFailure::Other)?;
            ctx.applied_heals
                .append(&mut loop_state.pending_speculative_heals);
            return Ok((resp, wire));
        }
        if is_key_failover_status(status) && loop_state.key_idx + 1 < order.len() {
            loop_state.key_idx += 1;
            ctx.notices.push((
                DiagnosticKey::ProviderAuthFailed,
                format!("key_failover_{}_of_{}", loop_state.key_idx + 1, order.len()),
            ));
            continue;
        }
        handle_http_error_response(resp, &mut wire, ctx, &mut loop_state).await?;
    }
}

/// The model list path: with a key, `OpenRouter` lists only the models the account's privacy
/// and provider settings allow, so the picker never offers one its requests would be refused.
fn models_path(provider: &ProviderProfile, keys: &KeyRing) -> &'static str {
    if !keys.is_empty() && bistre_protocol::dialect::is_openrouter_base(&provider.base_url) {
        bistre_protocol::dialect::OPENROUTER_KEYED_MODELS_PATH
    } else {
        provider.dialect.models_path()
    }
}

/// Fetches live models directly from the configured provider endpoint (zero hardcoded model tables),
/// rotating keys with instant failover and using the provider's chosen [`AuthMode`].
pub(crate) async fn fetch_models_with_auth(
    client: &HttpClient,
    provider: &ProviderProfile,
    keys: &KeyRing,
    auth_mode: AuthMode,
    allow_insecure_http: bool,
) -> BistreResult<Vec<ProviderModelInfo>> {
    if provider.requires_api_key() && keys.is_empty() {
        return Err(BistreError::new(DiagnosticKey::ProviderNotConfigured));
    }
    let base = provider.dialect.api_root(&provider.base_url);
    crate::privacy_policy::require_secure_provider_url(base, allow_insecure_http)?;
    let mut headers = HeaderMap::new();
    headers.insert(ACCEPT, HeaderValue::from_static("application/json"));
    if provider.dialect == ProviderDialect::Anthropic {
        headers.insert(
            "anthropic-version",
            HeaderValue::from_static(crate::request_body::resolved_anthropic_api_version()),
        );
    }
    let url = format!("{base}{}", models_path(provider, keys));
    let wire = WireRequest {
        dialect: provider.dialect,
        method: Method::GET,
        url,
        headers,
        body: None,
        auth: auth_mode,
        allow_insecure_http,
    };
    let mut notices = Vec::new();
    let resp = dispatch(client, wire, keys, &mut notices).await?;
    let bytes = tokio::time::timeout(
        CONTROL_PLANE_TIMEOUT,
        bistre_platform::http_clients::read_body_capped(
            resp,
            8 * 1024 * 1024,
            err_provider("json_decode"),
            err_provider("models_too_large"),
        ),
    )
    .await
    .map_err(|_| err_provider("connect"))??;
    let text = std::str::from_utf8(&bytes).map_err(|_| err_provider("json_decode"))?;
    parse_models_payload_str(provider.dialect, text).map_err(|_| err_provider("json_decode"))
}
