//! Pure-Rust HTTP & SSE provider wire adapters for Bistre (Spec 02 & Spec 03).
//!
//! Strictly implements the Big 3 + Custom `OpenAI`-Compatible dialects:
//! - `OpenAI` Responses API (`/v1/responses`, `store: false` stateless default)
//! - Google Gemini Interactions API (`/v1beta/interactions`, transparent `streamGenerateContent` downgrade)
//! - Anthropic Messages API (`/v1/messages`, stateless default)
//! - Custom `OpenAI`-Compatible (`/chat/completions` + `/models`)
//!
//! Every request goes through ONE dispatch path ([`dispatch`]): round-robin key rotation with
//! instant `401`/`403`/`429` failover, the ordered HTTP 400 heal ladder, the Gemini downgrade,
//! and typed failure classification with server retry hints (`error_policy`).

use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{LazyLock, OnceLock};
use std::time::{Duration, SystemTime};

use crate::http_clients::{HttpClient, HttpRequestBuilder, HttpResponse};
use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, GenerationParams, MoneyMicros, NodeRecord,
    ProviderDialect, ProviderModelInfo, ProviderProfile, UsageMetrics,
};
use http::header::{ACCEPT, CONTENT_TYPE, HeaderMap, HeaderValue};
use serde_json::Value;

use crate::credentials::{KeyRing, is_key_failover_status};
use crate::error_policy::{
    FailureKind, MAX_ERROR_BODY_SCAN_BYTES, MAX_HTTP_400_HEALS, classify_http_failure,
    failure_error, parse_retry_hint,
};
pub(crate) use crate::privacy_policy::{AuthMode, StreamRequestOptions, WireRequest};
use crate::providers::idle_timeout::StreamIdleTracker;
use crate::registry::ModelRates;
use crate::sse::SseFramer;
use crate::tool_spill::{err_invalid, err_provider, err_stream};
pub(crate) use crate::wire_stream::StreamOutcome;
use crate::wire_stream::StreamState;

pub(crate) use crate::tps_metrics::insert_stream_usage_meta;

/// Exact integer micro-USD cost from live registry rates (zero floats, zero hardcoded rates).
/// Loopback inference is free; an unpriced model is `None` (unknown, never guessed).
pub(crate) fn estimate_cost_micros(
    provider: &ProviderProfile,
    rates: Option<ModelRates>,
    usage: &UsageMetrics,
) -> Option<MoneyMicros> {
    if crate::net::is_loopback_url(&provider.base_url) || usage.is_zero() {
        return Some(MoneyMicros::ZERO);
    }
    rates.and_then(|r| r.cost_for_dialect(provider.dialect, usage))
}

static CRYPTO_PROVIDER_INIT: OnceLock<()> = OnceLock::new();

/// Ensures the `rustls` `ring` crypto provider is installed once before constructing [`HttpClient`].
pub(crate) fn ensure_tls_provider() {
    CRYPTO_PROVIDER_INIT.get_or_init(|| {
        // `Err` only means another provider was installed first, which is equally valid.
        if rustls::crypto::ring::default_provider()
            .install_default()
            .is_err()
        {
            tracing::debug!("rustls crypto provider already installed");
        }
    });
}

/// Builds or returns the shared wake-aware provider [`HttpClient`] (`D5-4`).
pub(crate) fn build_http_client() -> BistreResult<HttpClient> {
    crate::http_clients::shared_provider_client()
}

/// Evicts stale pre-sleep TCP/HTTP2 keepalive pools on OS wake or network change (`D5-4`).
pub(crate) fn evict_provider_http_pools() -> u64 {
    crate::http_clients::evict_idle_http_pools()
}

/// Per-request timeout for non-streaming provider control-plane calls (such as `/models`).
const CONTROL_PLANE_TIMEOUT: Duration = Duration::from_secs(30);
/// Upper bound for reading an HTTP error response body during dispatch.
const ERROR_BODY_READ_TIMEOUT: Duration = Duration::from_secs(15);

async fn read_error_body(mut resp: HttpResponse) -> String {
    let mut buf = Vec::new();
    let _timed_out = tokio::time::timeout(ERROR_BODY_READ_TIMEOUT, async {
        while buf.len() < MAX_ERROR_BODY_SCAN_BYTES {
            match resp.chunk().await {
                Ok(Some(chunk)) => buf.extend_from_slice(&chunk),
                Ok(None) | Err(_) => break,
            }
        }
    })
    .await
    .is_err();
    buf.truncate(MAX_ERROR_BODY_SCAN_BYTES);
    String::from_utf8_lossy(&buf).into_owned()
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
    let mut url =
        crate::url_parse::Url::parse(&wire.url).map_err(|_| err_invalid("provider_url"))?;
    if let (AuthMode::Query, Some(key)) = (wire.auth, key) {
        url.query_pairs_mut().append_pair("key", key);
    }
    let mut req = client.request(wire.method.clone(), url);
    if let Some(body) = &wire.body {
        let payload = serde_json::to_vec(body).map_err(|_| err_invalid("json_encode"))?;
        if !headers.contains_key(CONTENT_TYPE) {
            headers.insert(CONTENT_TYPE, HeaderValue::from_static("application/json"));
        }
        req = req.body(payload);
    }
    Ok(req.headers(headers))
}

/// The single provider dispatch path: key rotation + failover, surgical heal ladder, downgrade,
/// and typed failures carrying server retry hints.
pub(crate) async fn dispatch(
    client: &HttpClient,
    wire: WireRequest,
    keys: &KeyRing,
    notices: &mut Vec<(DiagnosticKey, String)>,
) -> BistreResult<HttpResponse> {
    dispatch_with_context(
        client,
        wire,
        keys,
        Some(CONTROL_PLANE_TIMEOUT),
        notices,
        &mut Vec::new(),
        true,
        &std::collections::HashMap::new(),
        &mut None,
    )
    .await
    .map(|(resp, _)| resp)
    .map_err(DispatchFailure::into_error)
}

struct HttpFailureCapture {
    dialect: ProviderDialect,
    status: u16,
    headers: HeaderMap,
    body: String,
    err: BistreError,
}

enum DispatchFailure {
    Http(Box<HttpFailureCapture>),
    Other(BistreError),
}

impl DispatchFailure {
    fn error(&self) -> &BistreError {
        match self {
            Self::Http(cap) => &cap.err,
            Self::Other(err) => err,
        }
    }

    fn into_error(self) -> BistreError {
        match self {
            Self::Http(cap) => cap.err,
            Self::Other(err) => err,
        }
    }
}

use crate::error_policy::{
    log_http_status_error, should_fallback_wire, try_apply_wire_heal_step, try_heal_header_error,
};

#[expect(
    clippy::too_many_arguments,
    reason = "Single transport dispatch returning both the HTTP response and the final sent wire."
)]
async fn dispatch_with_context<S: std::hash::BuildHasher>(
    client: &HttpClient,
    mut wire: WireRequest,
    keys: &KeyRing,
    request_timeout: Option<Duration>,
    notices: &mut Vec<(DiagnosticKey, String)>,
    applied_heals: &mut Vec<String>,
    allow_heal_and_fallback: bool,
    extracted_files: &std::collections::HashMap<String, String, S>,
    started_at_out: &mut Option<std::time::Instant>,
) -> Result<(HttpResponse, WireRequest), DispatchFailure> {
    let order = keys.rotation();
    let mut key_idx = 0_usize;
    let mut heal_cursor = 0_usize;
    let mut heals = 0_usize;
    let mut pending_speculative_heal: Option<String> = None;
    loop {
        // Reset TTFT clock right before every actual outbound attempt so failed retries,
        // heals, failovers, and downgrades never inflate TTFT or elapsed_ms.
        *started_at_out = Some(std::time::Instant::now());
        let mut req = build_attempt_request(client, &wire, order.get(key_idx).copied())
            .map_err(DispatchFailure::Other)?;
        if let Some(limit) = request_timeout {
            req = req.timeout(limit);
        }
        let resp = req.send().await.map_err(|err| {
            crate::diag_log::record(
                "warn",
                "http",
                &format!(
                    "connect failed dialect={} url={} err={err}",
                    wire.dialect.as_str(),
                    crate::diag_log::sanitize_url(&wire.url)
                ),
            );
            DispatchFailure::Other(err_provider("connect"))
        })?;
        let status = resp.status().as_u16();
        if resp.status().is_success() {
            check_captive_portal(&resp).map_err(DispatchFailure::Other)?;
            if let Some(code) = pending_speculative_heal.take() {
                applied_heals.push(code);
            }
            return Ok((resp, wire));
        }
        if is_key_failover_status(status) && key_idx + 1 < order.len() {
            key_idx += 1;
            notices.push((
                DiagnosticKey::ProviderAuthFailed,
                format!("key_failover_{}_of_{}", key_idx + 1, order.len()),
            ));
            continue;
        }
        let resp_headers = resp.headers().clone();
        let body_text = read_error_body(resp).await;
        let kind = classify_http_failure(status, &body_text);
        log_http_status_error(&wire, status, kind, &body_text);
        let can_heal = allow_heal_and_fallback
            && matches!(status, 400 | 422)
            && kind == FailureKind::BadRequest
            && heals < MAX_HTTP_400_HEALS;
        if can_heal && try_heal_header_error(&mut wire, &body_text, applied_heals) {
            pending_speculative_heal = None;
            heals += 1;
            continue;
        }
        if can_heal
            && try_apply_wire_heal_step(
                &mut wire,
                &mut heal_cursor,
                &body_text,
                extracted_files,
                applied_heals,
                &mut pending_speculative_heal,
                notices,
            )
        {
            heals += 1;
            continue;
        }
        if allow_heal_and_fallback
            && should_fallback_wire(wire.dialect, status, &body_text)
            && let Some(fallback) = wire.fallback.take()
        {
            pending_speculative_heal = None;
            if wire.dialect == ProviderDialect::GoogleGemini {
                applied_heals.push("fallback_gemini_generate_content".to_owned());
            }
            crate::diag_log::record(
                "info",
                "http",
                &format!(
                    "fallback from={} to={} after status={status}",
                    crate::diag_log::sanitize_url(&wire.url),
                    crate::diag_log::sanitize_url(&fallback.url)
                ),
            );
            wire = *fallback;
            heal_cursor = 0;
            heals = 0;
            continue;
        }
        let err = failure_error(
            kind,
            status,
            parse_retry_hint(&resp_headers, &body_text, SystemTime::now()),
            crate::finish::provider_reason(&body_text).as_deref(),
        );
        return Err(DispatchFailure::Http(Box::new(HttpFailureCapture {
            dialect: wire.dialect,
            status,
            headers: resp_headers,
            body: body_text,
            err,
        })));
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
        method: http::Method::GET,
        url,
        headers,
        body: None,
        auth: auth_mode,
        allow_insecure_http,
        fallback: None,
    };
    let mut notices = Vec::new();
    let resp = dispatch(client, wire, keys, &mut notices).await?;
    let bytes = tokio::time::timeout(
        CONTROL_PLANE_TIMEOUT,
        crate::http_clients::read_body_capped(
            resp,
            8 * 1024 * 1024,
            err_provider("json_decode"),
            err_provider("models_too_large"),
        ),
    )
    .await
    .map_err(|_| err_provider("connect"))??;
    let text = std::str::from_utf8(&bytes).map_err(|_| err_provider("json_decode"))?;
    let body: Value = serde_json::from_str(text).map_err(|_| err_provider("json_decode"))?;
    Ok(parse_models_payload(provider.dialect, &body))
}

/// Streams a real completion from one of the Big 3 + Custom dialects, invoking `on_delta`
/// for each text chunk, applying `GenerationParams`, and capturing exact token usage.
#[cfg(test)]
#[expect(
    clippy::too_many_arguments,
    reason = "Explicit immutable parameters avoid hidden global state in pure transport layer."
)]
pub(crate) async fn stream_completion<F>(
    client: &HttpClient,
    provider: &ProviderProfile,
    keys: &KeyRing,
    model: &str,
    system_prompt: &str,
    history: &[NodeRecord],
    gen_params: GenerationParams,
    stateless_default: bool,
    cancel_flag: &AtomicBool,
    on_delta: F,
) -> BistreResult<StreamOutcome>
where
    F: FnMut(&str) + Send,
{
    stream_completion_with_attachments(
        client,
        provider,
        keys,
        model,
        system_prompt,
        history,
        gen_params,
        stateless_default,
        None,
        cancel_flag,
        on_delta,
        |_| {},
    )
    .await
}

/// Streams a completion across all Big 3 + Custom dialects with full native multimodal,
/// PDF, Office document, audio, video, and plain-text attachment wire encoding.
#[cfg(test)]
#[expect(
    clippy::too_many_arguments,
    reason = "Explicit immutable parameters avoid hidden global state in pure transport layer."
)]
pub(crate) async fn stream_completion_with_attachments<F, T>(
    client: &HttpClient,
    provider: &ProviderProfile,
    keys: &KeyRing,
    model: &str,
    system_prompt: &str,
    history: &[NodeRecord],
    gen_params: GenerationParams,
    stateless_default: bool,
    data_dir: Option<&Path>,
    cancel_flag: &AtomicBool,
    on_delta: F,
    on_thinking: T,
) -> BistreResult<StreamOutcome>
where
    F: FnMut(&str) + Send,
    T: FnMut(&str) + Send,
{
    let opts = StreamRequestOptions {
        store: crate::provider_prefs::stores_on_server(
            stateless_default,
            provider.use_server_state_cache,
        ),
        private_requests: stateless_default,
        ..StreamRequestOptions::default()
    };
    stream_completion_with_options(
        client,
        provider,
        keys,
        model,
        system_prompt,
        history,
        gen_params,
        data_dir,
        &opts,
        cancel_flag,
        on_delta,
        on_thinking,
    )
    .await
}

/// Streams a completion with full replay context, native tools, prompt caching, and attachments.
#[expect(
    clippy::too_many_arguments,
    reason = "Explicit immutable parameters avoid hidden global state in pure transport layer."
)]
pub(crate) async fn stream_completion_with_options<F, T>(
    client: &HttpClient,
    provider: &ProviderProfile,
    keys: &KeyRing,
    model: &str,
    system_prompt: &str,
    history: &[NodeRecord],
    gen_params: GenerationParams,
    data_dir: Option<&Path>,
    options: &StreamRequestOptions<'_>,
    cancel_flag: &AtomicBool,
    on_delta: F,
    on_thinking: T,
) -> BistreResult<StreamOutcome>
where
    F: FnMut(&str) + Send,
    T: FnMut(&str) + Send,
{
    stream_completion_with_hop_guard(
        client,
        provider,
        keys,
        model,
        system_prompt,
        history,
        gen_params,
        data_dir,
        options,
        cancel_flag,
        on_delta,
        on_thinking,
        |_| std::future::ready(Ok(())),
    )
    .await
}

type HopGuardFuture<'a> = std::pin::Pin<Box<dyn Future<Output = BistreResult<()>> + Send + 'a>>;
type HopGuardFn<'a> = dyn FnMut(UsageMetrics) -> HopGuardFuture<'a> + Send + 'a;

/// Streams a completion with an async pre-hop guard invoked before each Gemini continuation hop.
#[expect(
    clippy::too_many_arguments,
    reason = "Explicit immutable parameters avoid hidden global state in pure transport layer."
)]
pub(crate) async fn stream_completion_with_hop_guard<F, T, H, Fut>(
    client: &HttpClient,
    provider: &ProviderProfile,
    keys: &KeyRing,
    model: &str,
    system_prompt: &str,
    history: &[NodeRecord],
    gen_params: GenerationParams,
    data_dir: Option<&Path>,
    options: &StreamRequestOptions<'_>,
    cancel_flag: &AtomicBool,
    mut on_delta: F,
    mut on_thinking: T,
    mut before_gemini_hop: H,
) -> BistreResult<StreamOutcome>
where
    F: FnMut(&str) + Send,
    T: FnMut(&str) + Send,
    H: FnMut(UsageMetrics) -> Fut + Send,
    Fut: Future<Output = BistreResult<()>> + Send,
{
    let mut hop_guard =
        move |usage: UsageMetrics| -> HopGuardFuture<'_> { Box::pin(before_gemini_hop(usage)) };
    stream_completion_inner(
        client,
        provider,
        keys,
        model,
        system_prompt,
        history,
        gen_params,
        data_dir,
        options,
        cancel_flag,
        &mut on_delta,
        &mut on_thinking,
        &mut hop_guard,
    )
    .await
}

#[expect(
    clippy::too_many_arguments,
    reason = "Explicit immutable parameters avoid hidden global state in pure transport layer."
)]
#[expect(
    clippy::too_many_lines,
    reason = "Single linear SSE transport, preupload, cancellation, and cleanup lifecycle."
)]
async fn stream_completion_inner(
    client: &HttpClient,
    provider: &ProviderProfile,
    keys: &KeyRing,
    model: &str,
    system_prompt: &str,
    history: &[NodeRecord],
    gen_params: GenerationParams,
    data_dir: Option<&Path>,
    options: &StreamRequestOptions<'_>,
    cancel_flag: &AtomicBool,
    mut on_delta: &mut (dyn FnMut(&str) + Send),
    mut on_thinking: &mut (dyn FnMut(&str) + Send),
    _before_gemini_hop: &mut HopGuardFn<'_>,
) -> BistreResult<StreamOutcome> {
    let clean_model = model.trim();
    if clean_model.is_empty() {
        return Err(BistreError::new(DiagnosticKey::ProviderModelRequired));
    }
    if provider.requires_api_key() && keys.is_empty() {
        return Err(BistreError::new(DiagnosticKey::ProviderNotConfigured));
    }

    let store_server_state = !options.private_requests && options.store;
    let base = provider.base_url.trim_end_matches('/');
    crate::privacy_policy::require_secure_provider_url(base, options.allow_insecure_http)?;
    let primary_key = keys.primary().unwrap_or("");
    let uploaded_tracker = std::sync::Arc::new(std::sync::Mutex::new(Vec::new()));
    let upload_ctx = crate::attachment_upload::DurablePreuploadCtx {
        client,
        storage: options.storage,
        provider_id: &provider.id,
        dialect: provider.dialect,
        base,
        api_key: primary_key,
        data_dir,
        store_server_state,
        allow_insecure_http: options.allow_insecure_http,
        ephemeral_tracker: Some(&uploaded_tracker),
    };
    let uploaded = tokio::select! {
        biased;
        () = until_cancelled(cancel_flag) => None,
        u = crate::attachment_upload::preupload_attachments_durable(&upload_ctx, history) => Some(u),
    };
    let Some(uploaded) = uploaded else {
        let partial = bistre_protocol::lock_or_recover(&uploaded_tracker, "ephemeral_tracker")
            .drain(..)
            .collect::<Vec<_>>();
        for (d, fid) in partial {
            crate::remote_cleanup::spawn_bounded_delete_retry(
                crate::remote_cleanup::DetachedDeleteTask {
                    client: client.clone(),
                    storage: options.storage.cloned(),
                    provider_id: provider.id.clone(),
                    dialect: d,
                    base_url: base.to_owned(),
                    api_key: zeroize::Zeroizing::new(primary_key.to_owned()),
                    file_id: fid,
                    allow_insecure_http: options.allow_insecure_http,
                },
            );
        }
        return Ok(StreamOutcome {
            cancelled: true,
            ..StreamOutcome::default()
        });
    };
    // Uploaded files belong to the key that uploaded them (the primary).
    let pinned_keys;
    let request_keys = if uploaded.refs.is_empty() {
        keys
    } else {
        pinned_keys = keys.primary_only();
        &pinned_keys
    };
    // Say which attachments the model will not get (missing, oversized, or unsupported media).
    let openrouter = bistre_protocol::dialect::is_openrouter_base(base);
    let unsent = data_dir.map_or_else(Vec::new, |dir| {
        crate::attachments::unsent_attachment_names_for_target(
            dir,
            history,
            &uploaded.refs,
            provider.dialect,
            openrouter,
            options.reads,
        )
    });
    let extracted_files = data_dir.map_or_else(std::collections::HashMap::new, |dir| {
        crate::off_worker::in_place(|| {
            crate::attachments::extract_input_file_fallbacks(dir, history, &uploaded.refs)
        })
    });
    let result: BistreResult<StreamOutcome> = async {
        let mut effective_opts = options.clone();
        if provider.dialect == ProviderDialect::Anthropic {
            let mut push_beta = |flag: bool, header: &str| {
                if flag
                    && !effective_opts
                        .anthropic_beta_headers
                        .iter()
                        .any(|b| b == header)
                {
                    effective_opts
                        .anthropic_beta_headers
                        .push(header.to_owned());
                }
            };
            push_beta(
                !uploaded.refs.is_empty(),
                bistre_protocol::dialect::ANTHROPIC_BETA_FILES,
            );
            push_beta(
                effective_opts.anthropic_server_compaction,
                bistre_protocol::dialect::ANTHROPIC_BETA_CONTEXT_MANAGEMENT,
            );
        }
        let build_wire = |opts: &StreamRequestOptions<'_>| {
            let w = crate::off_worker::in_place(|| {
                build_stream_request_full(
                    provider.dialect,
                    base,
                    clean_model,
                    system_prompt,
                    history,
                    gen_params.clone(),
                    store_server_state,
                    data_dir,
                    &uploaded.refs,
                    opts,
                )
            });
            if let (Some(id), Some(body)) = (options.raw_request_id, &w.body) {
                crate::raw_exchange::record_request_if_allowed(
                    id,
                    &w.url,
                    body,
                    options.private_requests,
                );
            }
            w
        };
        let effort = gen_params.reasoning_effort.clone();
        let allowed_tool_names = crate::long_decode::extract_allowed_tool_names(options.tools_wire);
        let mut state = StreamState::default();
        state.allowed_tool_names = allowed_tool_names.clone();
        let is_chained = store_server_state && effective_opts.previous_server_id.is_some();
        // When chained, attempt once WITHOUT blind heals or dialect downgrade; if rejected with
        // 400/404/410/422, rebuild the full unchained request on the same dialect first.
        let mut wire_tap = crate::run_machine::wire_tap::WireExchangeTap::new(
            crate::run_machine::wire_tap::WireTapInit {
                recorder: options.replay_recorder.clone(),
                private_requests: options.private_requests,
                request_id: options.raw_request_id.unwrap_or("live:llm"),
                dialect: provider.dialect,
                model: clean_model,
                system_prompt,
                history,
                tools_wire: options.tools_wire,
                previous_server_id: effective_opts.previous_server_id,
            },
        );
        let mut wire_to_send = build_wire(&effective_opts);
        let mut allow_heal = !is_chained;
        let mut idle_tracker = StreamIdleTracker::for_effort(&effort, tokio::time::Instant::now());
        let mut dispatched;
        loop {
            dispatched = tokio::select! {
                biased;
                () = until_cancelled(cancel_flag) => None,
                r = idle_tracker.next_chunk(Box::pin(dispatch_with_context(
                    client, wire_to_send, request_keys, None, &mut state.out.notices,
                    &mut state.out.applied_heals, allow_heal, &extracted_files, &mut state.started_at,
                ))) => Some(match r {
                    Ok(res) => res,
                    Err(_) => Err(DispatchFailure::Other(err_stream("idle_timeout"))),
                }),
            };
            if !allow_heal
                && let Some(Err(ref failure)) = dispatched
                && failure.error().detail_code.as_deref().is_some_and(|d| {
                    ["http_400", "http_404", "http_410", "http_422"]
                        .iter()
                        .any(|p| d.starts_with(p))
                })
            {
                effective_opts.previous_server_id = None;
                effective_opts.chain_first_new_index = 0;
                wire_tap.set_previous_server_id(None);
                state.out.notices.push((
                    DiagnosticKey::ProviderRequestHealed,
                    "heal_drop_server_chain".to_owned(),
                ));
                wire_to_send = build_wire(&effective_opts);
                allow_heal = true;
            } else {
                break;
            }
        }
        let Some(dispatched) = dispatched else {
            wire_tap.finish_cancelled();
            state.finalize_timing_at(std::time::Instant::now());
            state.out.cancelled = true;
            return Ok(state.out);
        };
        let (mut resp, baseline_wire) = match dispatched {
            Ok(pair) => pair,
            Err(failure) => {
                let err = match failure {
                    DispatchFailure::Http(cap) => {
                        wire_tap.finish_http_error(
                            cap.dialect,
                            cap.status,
                            &cap.headers,
                            &cap.err,
                            &cap.body,
                        );
                        cap.err
                    }
                    DispatchFailure::Other(err) => {
                        let retryable = err.key == DiagnosticKey::ProviderStreamInterrupted;
                        wire_tap.finish_stream_error(&err, retryable);
                        err
                    }
                };
                if !uploaded.refs.is_empty()
                    && matches!(
                        err.key,
                        DiagnosticKey::ProviderRequestFailed | DiagnosticKey::ProviderAuthFailed
                    )
                {
                    crate::attachments::evict_remote_file_cache(
                        data_dir,
                        provider.dialect,
                        base,
                        primary_key,
                    );
                }
                return Err(err);
            }
        };
        state.out.dispatched = true;

        let wire_dialect = baseline_wire.dialect;
        wire_tap.set_response(wire_dialect, resp.status().as_u16(), resp.headers());
        let mut sse = SseFramer::new();
        let mut epoch = resume_epoch();
        let mut last_byte = std::time::Instant::now();
        loop {
            if cancel_flag.load(Ordering::SeqCst) {
                state.out.cancelled = true;
                break;
            }
            let waited = tokio::select! {
                biased;
                () = until_cancelled(cancel_flag) => None,
                () = stalled_across_resume(epoch, last_byte) => Some(Ok(Err(None))),
                r = idle_tracker.next_chunk(resp.chunk()) => Some(r.map(|c| c.map_err(Some))),
            };
            let Some(waited) = waited else {
                state.out.cancelled = true;
                break;
            };
            let can_retry = |st: &StreamState| {
                crate::error_policy::may_retry_stream(&st.out.full_text, st.out.tool_calls.len())
                    && st.out.thinking_text.is_empty()
                    && !st.has_media()
            };
            let next_chunk = match waited {
                Ok(Ok(chunk)) => chunk,
                failure => {
                    let detail = match failure {
                        Err(_) => "idle_timeout",
                        Ok(Err(None)) => "resume_stall",
                        _ => "stream_io",
                    };
                    if can_retry(&state) {
                        let err = err_stream(detail);
                        wire_tap.finish_stream_error(&err, true);
                        return Err(err);
                    }
                    state.out.interrupted = true;
                    break;
                }
            };
            let Some(bytes) = next_chunk else {
                break;
            };
            last_byte = std::time::Instant::now();
            epoch = resume_epoch();
            if let Some(id) = options.raw_request_id {
                crate::raw_exchange::append_response_if_allowed(id, &bytes, options.private_requests);
            }
            if cancel_flag.load(Ordering::SeqCst) {
                state.out.cancelled = true;
                break;
            }
            let frames = match sse.push_frames(&bytes) {
                Ok(frames) => frames,
                Err(err) => {
                    if can_retry(&state) {
                        let retryable = err.key == DiagnosticKey::ProviderStreamInterrupted;
                        wire_tap.finish_stream_error(&err, retryable);
                        return Err(err);
                    }
                    crate::events::warn_err(&err, "stream stopped after output; reply kept as interrupted");
                    state.out.interrupted = true;
                    break;
                }
            };
            for frame in frames {
                wire_tap.push_frame(&frame);
                let before = state.semantic_delta_count;
                state.handle_frame(wire_dialect, &frame, &mut on_delta, &mut on_thinking);
                idle_tracker.observe_frame(&state, before);
            }
            if state.terminal.is_hard() {
                break;
            }
        }
        for frame in sse.finish_frames() {
            wire_tap.push_frame(&frame);
            state.handle_frame(wire_dialect, &frame, &mut on_delta, &mut on_thinking);
        }
        let tail = state.text_norm.finish();
        if !tail.is_empty() {
            state.out.full_text.push_str(&tail);
            on_delta(&tail);
        }
        let finish_res = crate::long_decode::finish_stream(wire_dialect, &mut state);
        wire_tap.finish_outcome(state.out.cancelled, state.out.interrupted, &finish_res);
        finish_res?;

        Ok(state.out)
    }
    .await;
    // Files uploaded for this request alone (`store: false`) are deleted on every path
    // (success, error, and Stop), with bounded retry + SQLite durability on transient failures.
    let cleanup_ctx = crate::remote_cleanup::EphemeralCleanupCtx {
        client,
        storage: options.storage,
        provider_id: &provider.id,
        base_url: base,
        api_key: primary_key,
        allow_insecure_http: options.allow_insecure_http,
    };
    crate::remote_cleanup::cleanup_ephemeral_uploads(&cleanup_ctx, &uploaded.ephemeral_ids).await;
    result.map(|mut out| {
        out.notices.extend(
            unsent
                .into_iter()
                .map(|name| (DiagnosticKey::AttachmentNotSent, name)),
        );
        out
    })
}

/// Watch channel bumped each time the app comes back to the foreground or the system wakes
/// (zero periodic timer wakeups while silent).
static RESUME_WATCH: LazyLock<tokio::sync::watch::Sender<u64>> =
    LazyLock::new(|| tokio::sync::watch::channel(0_u64).0);
/// Watch channel bumped whenever any active run's cancel flag is triggered (zero busy polling).
static CANCEL_WATCH: LazyLock<tokio::sync::watch::Sender<u64>> =
    LazyLock::new(|| tokio::sync::watch::channel(0_u64).0);

fn resume_epoch() -> u64 {
    *RESUME_WATCH.borrow()
}

/// How long a stream may have been silent before a resume ends it. A live stream sends
/// something well within this; one that died while the app was away never will.
#[cfg(not(test))]
const RESUME_STALL_AFTER: Duration = Duration::from_secs(15);
#[cfg(test)]
const RESUME_STALL_AFTER: Duration = Duration::from_millis(500);

/// The app came back (or the system woke); streams silent for longer than
/// [`RESUME_STALL_AFTER`] end now instead of waiting out their idle timeout.
pub(crate) fn note_app_resumed() {
    RESUME_WATCH.send_modify(|v| *v = v.wrapping_add(1));
}

/// Sets `flag` and immediately wakes every [`until_cancelled`] waiter via `tokio::sync::watch`.
pub(crate) fn trigger_cancel(flag: &AtomicBool) {
    flag.store(true, Ordering::SeqCst);
    CANCEL_WATCH.send_modify(|v| *v = v.wrapping_add(1));
}

/// Resolves once a resume happened after `seen_epoch` while the stream had been silent for
/// [`RESUME_STALL_AFTER`] since `last_byte` (event-driven; zero busy polling).
async fn stalled_across_resume(seen_epoch: u64, last_byte: std::time::Instant) {
    let mut rx = RESUME_WATCH.subscribe();
    loop {
        if *rx.borrow_and_update() != seen_epoch {
            if let Some(rem) = RESUME_STALL_AFTER.checked_sub(last_byte.elapsed()) {
                tokio::time::sleep(rem).await;
            }
            return;
        }
        if rx.changed().await.is_err() {
            std::future::pending::<()>().await;
        }
    }
}

/// Resolves once `flag` is set without periodic timer polling.
pub(crate) async fn until_cancelled(flag: &AtomicBool) {
    let mut rx = CANCEL_WATCH.subscribe();
    loop {
        if flag.load(Ordering::SeqCst) {
            return;
        }
        if rx.changed().await.is_err() {
            std::future::pending::<()>().await;
        }
    }
}

fn check_captive_portal(resp: &HttpResponse) -> BistreResult<()> {
    if resp.status().is_success()
        && let Some(val) = resp.headers().get(CONTENT_TYPE)
        && let Ok(ct) = val.to_str()
        && ct.to_ascii_lowercase().contains("text/html")
    {
        return Err(BistreError::new(DiagnosticKey::NetworkCaptivePortal));
    }
    Ok(())
}

#[cfg(test)]
pub(crate) use crate::request_body::build_stream_request;
pub(crate) use crate::request_body::build_stream_request_full;
pub(crate) use crate::wire_parse::parse_models_payload;
#[cfg(test)]
pub(crate) use crate::wire_parse::{
    extract_sse_delta, extract_sse_thinking_delta, is_terminal_event, merge_sse_usage,
};

#[cfg(test)]
#[path = "providers_tests.rs"]
mod tests;
