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
use std::sync::OnceLock;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, SystemTime};

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, GenerationParams, MoneyMicros, NodeRecord,
    ProviderDialect, ProviderModelInfo, ProviderProfile, UsageMetrics,
};
use reqwest::header::{ACCEPT, CONTENT_TYPE, HeaderMap, HeaderValue};
use serde_json::Value;

use crate::credentials::{KeyRing, is_key_failover_status};
use crate::error_policy::{
    FailureKind, MAX_ERROR_BODY_SCAN_BYTES, MAX_HTTP_400_HEALS, classify_http_failure,
    failure_error, parse_retry_hint,
};
pub(crate) use crate::privacy_policy::{AuthMode, StreamRequestOptions, WireRequest};
use crate::registry::ModelRates;
use crate::sse::{INITIAL_LINE_TIMEOUT, STREAMING_LINE_TIMEOUT, SseFramer};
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
    rates.and_then(|r| {
        let base = r.cost_for_dialect(provider.dialect, usage)?;
        let scaled = if usage.fast_speed || usage.priority_tier {
            base.as_micros().saturating_mul(2)
        } else if usage.flex_tier {
            base.as_micros() / 2
        } else {
            base.as_micros()
        };
        Some(MoneyMicros::from_micros(scaled))
    })
}

static CRYPTO_PROVIDER_INIT: OnceLock<()> = OnceLock::new();

/// Ensures the `rustls` `ring` crypto provider is installed once before constructing `reqwest::Client`.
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

/// Builds the shared provider `reqwest::Client` (see [`crate::http_clients::provider_client`]).
pub(crate) fn build_http_client() -> BistreResult<reqwest::Client> {
    crate::http_clients::provider_client()
}

async fn read_error_body(mut resp: reqwest::Response) -> String {
    let mut buf = Vec::new();
    while buf.len() < MAX_ERROR_BODY_SCAN_BYTES {
        match resp.chunk().await {
            Ok(Some(chunk)) => buf.extend_from_slice(&chunk),
            Ok(None) | Err(_) => break,
        }
    }
    buf.truncate(MAX_ERROR_BODY_SCAN_BYTES);
    String::from_utf8_lossy(&buf).into_owned()
}

/// Builds one authenticated `reqwest::RequestBuilder` without mutating `wire.url`.
fn build_attempt_request(
    client: &reqwest::Client,
    wire: &WireRequest,
    key: Option<&str>,
) -> BistreResult<reqwest::RequestBuilder> {
    crate::privacy_policy::require_secure_provider_url(&wire.url, wire.allow_insecure_http)?;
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
    let mut url = reqwest::Url::parse(&wire.url)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InvalidInput, "provider_url"))?;
    if let (AuthMode::Query, Some(key)) = (wire.auth, key) {
        url.query_pairs_mut().append_pair("key", key);
    }
    let mut req = client.request(wire.method.clone(), url).headers(headers);
    if let Some(body) = &wire.body {
        req = req.json(body);
    }
    Ok(req)
}

/// The single provider dispatch path: key rotation + failover, surgical heal ladder, downgrade,
/// and typed failures carrying server retry hints.
pub(crate) async fn dispatch(
    client: &reqwest::Client,
    wire: WireRequest,
    keys: &KeyRing,
    notices: &mut Vec<(DiagnosticKey, String)>,
) -> BistreResult<reqwest::Response> {
    let empty = std::collections::HashMap::new();
    let mut heals = Vec::new();
    let mut started_at = None;
    dispatch_with_context(
        client,
        wire,
        keys,
        notices,
        &mut heals,
        true,
        &empty,
        &mut started_at,
    )
    .await
    .map(|(resp, _)| resp)
}

use crate::error_policy::{
    log_http_status_error, should_fallback_wire, try_apply_wire_heal, try_heal_header_error,
};

#[expect(
    clippy::too_many_arguments,
    reason = "Single transport dispatch returning both the HTTP response and the final sent wire."
)]
async fn dispatch_with_context<S: std::hash::BuildHasher>(
    client: &reqwest::Client,
    mut wire: WireRequest,
    keys: &KeyRing,
    notices: &mut Vec<(DiagnosticKey, String)>,
    applied_heals: &mut Vec<String>,
    allow_heal_and_fallback: bool,
    extracted_files: &std::collections::HashMap<String, String, S>,
    started_at_out: &mut Option<std::time::Instant>,
) -> BistreResult<(reqwest::Response, WireRequest)> {
    let order = keys.rotation();
    let mut key_idx = 0_usize;
    let mut heal_cursor = 0_usize;
    let mut heals = 0_usize;
    loop {
        // Reset TTFT clock right before every actual outbound attempt so failed retries,
        // heals, failovers, and downgrades never inflate TTFT or elapsed_ms.
        *started_at_out = Some(std::time::Instant::now());
        let req = build_attempt_request(client, &wire, order.get(key_idx).copied())?;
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
            BistreError::with_detail(DiagnosticKey::ProviderRequestFailed, "connect")
        })?;
        let status = resp.status().as_u16();
        if resp.status().is_success() {
            check_captive_portal(&resp)?;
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
        if allow_heal_and_fallback
            && matches!(status, 400 | 422)
            && kind == FailureKind::BadRequest
            && heals < MAX_HTTP_400_HEALS
            && try_heal_header_error(&mut wire, &body_text, applied_heals)
        {
            heals += 1;
            continue;
        }
        if allow_heal_and_fallback
            && matches!(status, 400 | 422)
            && kind == FailureKind::BadRequest
            && heals < MAX_HTTP_400_HEALS
            && try_apply_wire_heal(
                &mut wire,
                &mut heal_cursor,
                &body_text,
                extracted_files,
                applied_heals,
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
        return Err(failure_error(
            kind,
            status,
            parse_retry_hint(&resp_headers, &body_text, SystemTime::now()),
            crate::finish::provider_reason(&body_text).as_deref(),
        ));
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
    client: &reqwest::Client,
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
            HeaderValue::from_static(bistre_protocol::dialect::ANTHROPIC_API_VERSION),
        );
    }
    let url = format!("{base}{}", models_path(provider, keys));
    let wire = WireRequest {
        dialect: provider.dialect,
        method: reqwest::Method::GET,
        url,
        headers,
        body: None,
        auth: auth_mode,
        allow_insecure_http,
        fallback: None,
    };
    let mut notices = Vec::new();
    let resp = dispatch(client, wire, keys, &mut notices).await?;
    let body: Value = resp.json().await.map_err(|_| {
        BistreError::with_detail(DiagnosticKey::ProviderRequestFailed, "json_decode")
    })?;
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
    client: &reqwest::Client,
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
    client: &reqwest::Client,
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
#[expect(
    clippy::too_many_lines,
    reason = "Single linear SSE transport, preupload, cancellation, and cleanup lifecycle."
)]
pub(crate) async fn stream_completion_with_options<F, T>(
    client: &reqwest::Client,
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
) -> BistreResult<StreamOutcome>
where
    F: FnMut(&str) + Send,
    T: FnMut(&str) + Send,
{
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
    let uploaded_tracker = std::sync::Arc::new(std::sync::Mutex::new(Vec::<(
        ProviderDialect,
        String,
    )>::new()));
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
            if !uploaded.refs.is_empty()
                && !effective_opts
                    .anthropic_beta_headers
                    .iter()
                    .any(|b| b == bistre_protocol::dialect::ANTHROPIC_BETA_FILES)
            {
                effective_opts
                    .anthropic_beta_headers
                    .push(bistre_protocol::dialect::ANTHROPIC_BETA_FILES.to_owned());
            }
            if effective_opts.anthropic_server_compaction
                && history.len() >= 8
                && history
                    .iter()
                    .any(|n| n.role == bistre_protocol::NodeRole::Tool)
                && !effective_opts
                    .anthropic_beta_headers
                    .iter()
                    .any(|b| b == bistre_protocol::dialect::ANTHROPIC_BETA_CONTEXT_MANAGEMENT)
            {
                effective_opts
                    .anthropic_beta_headers
                    .push(bistre_protocol::dialect::ANTHROPIC_BETA_CONTEXT_MANAGEMENT.to_owned());
            }
        }
        // The build reads attachment files from disk.
        let wire = crate::off_worker::in_place(|| {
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
                &effective_opts,
            )
        });
        if let (Some(id), Some(body)) = (options.raw_request_id, &wire.body) {
            crate::raw_exchange::record_request_if_allowed(
                id,
                &wire.url,
                body,
                options.private_requests,
            );
        }
        let mut state = StreamState::default();
        let is_chained = store_server_state && effective_opts.previous_server_id.is_some();
        // When chained, attempt once WITHOUT blind heals or dialect downgrade; if rejected with
        // 400/404, rebuild the full unchained request on the same dialect first.
        let mut dispatched = tokio::select! {
            biased;
            () = until_cancelled(cancel_flag) => None,
            r = dispatch_with_context(
                client,
                wire,
                request_keys,
                &mut state.out.notices,
                &mut state.out.applied_heals,
                !is_chained,
                &extracted_files,
                &mut state.started_at,
            ) => Some(r),
        };
        if is_chained
            && let Some(Err(ref err)) = dispatched
            && err
                .detail_code
                .as_deref()
                .is_some_and(|d| d.starts_with("http_400") || d.starts_with("http_404"))
        {
            effective_opts.previous_server_id = None;
            effective_opts.chain_first_new_index = 0;
            state.out.notices.push((
                DiagnosticKey::ProviderRequestHealed,
                "heal_drop_server_chain".to_owned(),
            ));
            let unchained = crate::off_worker::in_place(|| {
                build_stream_request_full(
                    provider.dialect,
                    base,
                    clean_model,
                    system_prompt,
                    history,
                    gen_params,
                    store_server_state,
                    data_dir,
                    &uploaded.refs,
                    &effective_opts,
                )
            });
            if let (Some(id), Some(body)) = (options.raw_request_id, &unchained.body) {
                crate::raw_exchange::record_request_if_allowed(
                    id,
                    &unchained.url,
                    body,
                    options.private_requests,
                );
            }
            dispatched = tokio::select! {
                biased;
                () = until_cancelled(cancel_flag) => None,
                r = dispatch_with_context(
                    client,
                    unchained,
                    request_keys,
                    &mut state.out.notices,
                    &mut state.out.applied_heals,
                    true,
                    &extracted_files,
                    &mut state.started_at,
                ) => Some(r),
            };
        }
        let Some(dispatched) = dispatched else {
            state.finalize_timing_at(std::time::Instant::now());
            state.out.cancelled = true;
            return Ok(state.out);
        };
        let (mut resp, baseline_wire) = match dispatched {
            Ok(pair) => pair,
            Err(err) => {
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

        let mut sse = SseFramer::new();
        let mut received_any = false;
        let mut epoch = resume_epoch();
        let mut last_byte = std::time::Instant::now();
        loop {
            if cancel_flag.load(Ordering::SeqCst) {
                state.out.cancelled = true;
                break;
            }
            let idle = if received_any {
                STREAMING_LINE_TIMEOUT
            } else {
                INITIAL_LINE_TIMEOUT
            };
            let waited = tokio::select! {
                biased;
                () = until_cancelled(cancel_flag) => None,
                () = stalled_across_resume(epoch, last_byte) => Some(Ok(Err(None))),
                r = tokio::time::timeout(idle, resp.chunk()) => Some(r.map(|c| c.map_err(Some))),
            };
            let Some(waited) = waited else {
                state.out.cancelled = true;
                break;
            };
            let next_chunk = match waited {
                Ok(Ok(chunk)) => chunk,
                failure => {
                    let detail = match failure {
                        Err(_) => "idle_timeout",
                        Ok(Err(None)) => "resume_stall",
                        _ => "stream_io",
                    };
                    // Once any output reached the user the request is paid and visible: keep it and
                    // mark the reply interrupted. Only a stream that produced nothing may be retried.
                    if crate::error_policy::may_retry_stream(
                        &state.out.full_text,
                        state.out.tool_calls.len(),
                    ) && state.out.thinking_text.is_empty()
                    {
                        return Err(BistreError::with_detail(
                            DiagnosticKey::ProviderStreamInterrupted,
                            detail,
                        ));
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
            received_any = true;
            if let Some(id) = options.raw_request_id {
                crate::raw_exchange::append_response_if_allowed(
                    id,
                    &bytes,
                    options.private_requests,
                );
            }
            if cancel_flag.load(Ordering::SeqCst) {
                state.out.cancelled = true;
                break;
            }
            let payloads = match sse.push_bytes(&bytes) {
                Ok(payloads) => payloads,
                Err(err) => {
                    // The buffer cap follows the dropped-stream rule. Retry only when nothing
                    // was shown; otherwise keep the paid, visible output and mark it interrupted.
                    if crate::error_policy::may_retry_stream(
                        &state.out.full_text,
                        state.out.tool_calls.len(),
                    ) && state.out.thinking_text.is_empty()
                    {
                        return Err(err);
                    }
                    tracing::warn!(
                        key = err.key.as_key(),
                        detail = err.detail_code.as_deref().unwrap_or_default(),
                        "stream stopped after output; reply kept as interrupted"
                    );
                    state.out.interrupted = true;
                    break;
                }
            };
            for payload in payloads {
                state.handle_payload(provider.dialect, &payload, &mut on_delta, &mut on_thinking);
            }
            if state.terminal.is_hard() {
                break;
            }
        }
        for payload in sse.finish() {
            state.handle_payload(provider.dialect, &payload, &mut on_delta, &mut on_thinking);
        }
        let tail = state.text_norm.finish();
        if !tail.is_empty() {
            state.out.full_text.push_str(&tail);
            on_delta(&tail);
        }
        state.finalize(provider.dialect);

        // An error frame (or a plain JSON error body) is the real ending. Without
        // output, a retryable one (overload, server error) takes the retry path and anything
        // else fails at once with the provider's reason; after output, the reply is kept and
        // marked interrupted.
        if let Some(crate::finish::FinishKind::Error { retryable, code }) = state.out.finish.clone()
            && !state.out.cancelled
        {
            let no_output = state.out.full_text.is_empty()
                && state.out.thinking_text.is_empty()
                && state.out.tool_calls.is_empty();
            if no_output {
                let mut detail = format!("stream_error:{}", crate::finish::sanitize_reason(&code));
                if let Some(reason) = state.out.error_reason.as_deref() {
                    detail.push_str(";reason=");
                    detail.push_str(reason);
                }
                let key = if retryable {
                    DiagnosticKey::ProviderStreamInterrupted
                } else {
                    DiagnosticKey::ProviderRequestFailed
                };
                return Err(BistreError::with_detail(key, detail));
            }
            state.out.interrupted = true;
        }

        if !state.out.cancelled && !state.terminal.is_seen() {
            if state.out.full_text.is_empty()
                && state.out.thinking_text.is_empty()
                && state.out.tool_calls.is_empty()
            {
                return Err(BistreError::with_detail(
                    DiagnosticKey::ProviderStreamInterrupted,
                    "eof_before_output",
                ));
            }
            state.out.interrupted = true;
        }
        // Opt-in server-side `background: true` SSE stream resume on drop (only when storing).
        if state.out.interrupted
            && !state.out.cancelled
            && options.background_long_decode
            && store_server_state
        {
            crate::long_decode::try_resume_background_stream(
                client,
                provider.dialect,
                base,
                options.auth_mode,
                request_keys,
                cancel_flag,
                &mut state,
                &mut on_delta,
                &mut on_thinking,
            )
            .await;
        }
        // Gemini client-side Long Decode continuation loop (up to MAX_CONTINUATION_HOPS).
        if provider.dialect == ProviderDialect::GoogleGemini && !options.disable_continuation {
            crate::long_decode::run_gemini_continuation_hops(
                client,
                &baseline_wire,
                request_keys,
                store_server_state,
                cancel_flag,
                &mut state.out,
                &mut on_delta,
                &mut on_thinking,
            )
            .await;
        }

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
static RESUME_WATCH: OnceLock<tokio::sync::watch::Sender<u64>> = OnceLock::new();
/// Watch channel bumped whenever any active run's cancel flag is triggered (zero busy polling).
static CANCEL_WATCH: OnceLock<tokio::sync::watch::Sender<u64>> = OnceLock::new();

fn resume_tx() -> &'static tokio::sync::watch::Sender<u64> {
    RESUME_WATCH.get_or_init(|| tokio::sync::watch::channel(0_u64).0)
}

fn cancel_tx() -> &'static tokio::sync::watch::Sender<u64> {
    CANCEL_WATCH.get_or_init(|| tokio::sync::watch::channel(0_u64).0)
}

fn resume_epoch() -> u64 {
    *resume_tx().borrow()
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
    resume_tx().send_modify(|v| *v = v.wrapping_add(1));
}

/// Sets `flag` and immediately wakes every [`until_cancelled`] waiter via `tokio::sync::watch`.
pub(crate) fn trigger_cancel(flag: &AtomicBool) {
    flag.store(true, Ordering::SeqCst);
    cancel_tx().send_modify(|v| *v = v.wrapping_add(1));
}

/// Resolves once a resume happened after `seen_epoch` while the stream had been silent for
/// [`RESUME_STALL_AFTER`] since `last_byte` (event-driven; zero busy polling).
async fn stalled_across_resume(seen_epoch: u64, last_byte: std::time::Instant) {
    let mut rx = resume_tx().subscribe();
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
    let mut rx = cancel_tx().subscribe();
    loop {
        if flag.load(Ordering::SeqCst) {
            return;
        }
        if rx.changed().await.is_err() {
            std::future::pending::<()>().await;
        }
    }
}

fn check_captive_portal(resp: &reqwest::Response) -> BistreResult<()> {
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
