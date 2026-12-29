//! Exact pre-send provider token counting over official provider endpoints:
//! - Anthropic: `POST /v1/messages/count_tokens`
//! - Google Gemini: `POST /v1beta/models/{model}:countTokens`
//! - `OpenAI` Responses: `POST /v1/responses/input_tokens`
//!
//! All failures, timeouts, unauthenticated states, and unsupported/local providers return
//! `None` so callers fall back seamlessly to the local script- and syntax-aware estimator.

use std::collections::HashMap;
use std::path::Path;
use std::time::Duration;

use bistre_protocol::token_count_wire::{
    ExactTokenCountCache, TokenCountCacheKey, build_count_tokens_body, count_tokens_url,
    parse_count_tokens_response,
};
use bistre_protocol::{GenerationParams, NodeRecord, ProviderDialect, ProviderProfile};

use crate::credentials::{KeyRing, is_key_failover_status};
use crate::http_clients::{HttpClient, HttpResponse};
use crate::http_types::{ACCEPT, CONTENT_TYPE, HeaderMap, HeaderValue, Method};
use crate::providers::{StreamRequestOptions, WireRequest, build_attempt_request, request_body};

/// Maximum wall-clock wait for an exact pre-send token count request before falling back.
pub(crate) const TOKEN_COUNT_TIMEOUT: Duration = Duration::from_secs(3);
/// Upper bound on bytes read from a token-counting JSON response.
const MAX_COUNT_RESPONSE_BYTES: usize = 64 * 1024;

fn count_headers(dialect: ProviderDialect, options: &StreamRequestOptions<'_>) -> HeaderMap {
    let mut headers = HeaderMap::new();
    headers.insert(CONTENT_TYPE, HeaderValue::from_static("application/json"));
    headers.insert(ACCEPT, HeaderValue::from_static("application/json"));
    if dialect == ProviderDialect::Anthropic {
        headers.insert(
            "anthropic-version",
            HeaderValue::from_static(request_body::resolved_anthropic_api_version()),
        );
        if !options.anthropic_beta_headers.is_empty()
            && let Ok(val) = HeaderValue::from_str(&options.anthropic_beta_headers.join(","))
        {
            headers.insert("anthropic-beta", val);
        }
    }
    for h in &options.extra_headers {
        headers.insert(h.name().clone(), h.value().clone());
    }
    headers
}

#[expect(
    clippy::too_many_arguments,
    reason = "Explicit immutable parameters keep count-request construction pure and aligned with request_body."
)]
fn build_count_payload_and_key(
    provider: &ProviderProfile,
    model: &str,
    system_prompt: &str,
    history: &[NodeRecord],
    gen_params: &GenerationParams,
    data_dir: Option<&Path>,
    options: &StreamRequestOptions<'_>,
) -> Option<(Vec<u8>, TokenCountCacheKey)> {
    let empty_refs: HashMap<String, String> = HashMap::new();
    let raw_body = match provider.dialect {
        ProviderDialect::Anthropic => request_body::anthropic_messages_body(
            model,
            system_prompt,
            history,
            gen_params,
            data_dir,
            &empty_refs,
            options,
        ),
        ProviderDialect::GoogleGemini => request_body::gemini_generate_content_body(
            system_prompt,
            history,
            gen_params,
            data_dir,
            &empty_refs,
            options,
        ),
        ProviderDialect::OpenAi => request_body::openai_responses_body(
            model,
            system_prompt,
            history,
            gen_params,
            options.store,
            data_dir,
            &empty_refs,
            options,
        ),
        ProviderDialect::CustomOpenAi | ProviderDialect::Unknown => return None,
    };
    let raw_bytes = match raw_body.into_json_bytes() {
        Ok(bytes) => bytes,
        Err(err) => {
            tracing::debug!(error = %err, "exact token count request serialization failed");
            return None;
        }
    };
    let count_bytes = build_count_tokens_body(provider.dialect, model, &raw_bytes)?;
    let key = TokenCountCacheKey::from_request(provider.dialect, &provider.id, model, &count_bytes);
    Some((count_bytes, key))
}

async fn read_bounded_bytes(mut resp: HttpResponse) -> Option<Vec<u8>> {
    let mut buf = Vec::new();
    while buf.len() < MAX_COUNT_RESPONSE_BYTES {
        match resp.chunk().await {
            Ok(Some(chunk)) => {
                let remaining = MAX_COUNT_RESPONSE_BYTES - buf.len();
                let take = chunk.len().min(remaining);
                if let Some(slice) = chunk.get(..take) {
                    buf.extend_from_slice(slice);
                }
            }
            Ok(None) => break,
            Err(err) => {
                tracing::debug!(error = %err, "exact token count response read failed");
                return None;
            }
        }
    }
    Some(buf)
}

async fn send_count_request(
    client: &HttpClient,
    wire: &WireRequest,
    keys: &KeyRing,
) -> Option<u64> {
    let order = keys.rotation();
    let total = order.len().max(1);
    for idx in 0..total {
        let key = order.get(idx).copied();
        let req = match build_attempt_request(client, wire, key) {
            Ok(r) => r,
            Err(err) => {
                tracing::debug!(key = err.key.as_key(), "exact token count request rejected");
                return None;
            }
        };
        let resp = match req.send().await {
            Ok(r) => r,
            Err(err) => {
                tracing::debug!(
                    dialect = wire.dialect.as_str(),
                    error = %err,
                    "exact token count HTTP send failed"
                );
                return None;
            }
        };
        let status = resp.status().as_u16();
        if resp.status().is_success() {
            let bytes = read_bounded_bytes(resp).await?;
            return parse_count_tokens_response(wire.dialect, &bytes);
        }
        if is_key_failover_status(status) && idx + 1 < order.len() {
            continue;
        }
        tracing::debug!(
            dialect = wire.dialect.as_str(),
            status,
            "exact token count endpoint returned non-success status"
        );
        return None;
    }
    None
}

/// Synchronously looks up an already-cached exact input token count for the request payload
/// without performing any network I/O.
#[expect(
    clippy::too_many_arguments,
    reason = "Explicit immutable parameters mirror build_count_wire_request."
)]
pub(crate) fn lookup_cached_input_tokens(
    cache: &ExactTokenCountCache,
    provider: &ProviderProfile,
    model: &str,
    system_prompt: &str,
    history: &[NodeRecord],
    gen_params: &GenerationParams,
    data_dir: Option<&Path>,
    options: &StreamRequestOptions<'_>,
) -> Option<u64> {
    count_tokens_url(
        provider.dialect,
        &provider.base_url,
        model,
        options.endpoint_path,
    )?;
    let (_, key) = build_count_payload_and_key(
        provider,
        model,
        system_prompt,
        history,
        gen_params,
        data_dir,
        options,
    )?;
    cache.get(&key)
}

/// Counts exact input tokens via the provider's official endpoint with bounded TTL/LRU caching
/// and graceful `None` fallback on errors, timeouts, unauthenticated states, or unsupported dialects.
#[expect(
    clippy::too_many_arguments,
    reason = "Explicit immutable parameters match stream_completion and avoid hidden global state."
)]
pub(crate) async fn count_exact_input_tokens(
    client: &HttpClient,
    cache: &ExactTokenCountCache,
    provider: &ProviderProfile,
    keys: &KeyRing,
    model: &str,
    system_prompt: &str,
    history: &[NodeRecord],
    gen_params: &GenerationParams,
    data_dir: Option<&Path>,
    options: &StreamRequestOptions<'_>,
) -> Option<u64> {
    count_exact_input_tokens_with_timeout(
        client,
        cache,
        provider,
        keys,
        model,
        system_prompt,
        history,
        gen_params,
        data_dir,
        options,
        TOKEN_COUNT_TIMEOUT,
    )
    .await
}

#[expect(
    clippy::too_many_arguments,
    reason = "Explicit timeout parameter enables deterministic timeout fallback tests."
)]
pub(crate) async fn count_exact_input_tokens_with_timeout(
    client: &HttpClient,
    cache: &ExactTokenCountCache,
    provider: &ProviderProfile,
    keys: &KeyRing,
    model: &str,
    system_prompt: &str,
    history: &[NodeRecord],
    gen_params: &GenerationParams,
    data_dir: Option<&Path>,
    options: &StreamRequestOptions<'_>,
    timeout: Duration,
) -> Option<u64> {
    if provider.requires_api_key() && keys.is_empty() {
        return None;
    }
    let url = count_tokens_url(
        provider.dialect,
        &provider.base_url,
        model,
        options.endpoint_path,
    )?;
    let (count_bytes, cache_key) = build_count_payload_and_key(
        provider,
        model,
        system_prompt,
        history,
        gen_params,
        data_dir,
        options,
    )?;
    if let Some(cached) = cache.get(&cache_key) {
        return Some(cached);
    }
    let wire = WireRequest {
        dialect: provider.dialect,
        method: Method::POST,
        url,
        headers: count_headers(provider.dialect, options),
        body: Some(crate::privacy_policy::WireBody::JsonBytes(count_bytes)),
        auth: options.auth_mode,
        allow_insecure_http: options.allow_insecure_http,
    };
    let tokens = match tokio::time::timeout(timeout, send_count_request(client, &wire, keys)).await
    {
        Ok(Some(count)) => count,
        Ok(None) => return None,
        Err(_) => {
            tracing::debug!(
                dialect = provider.dialect.as_str(),
                "exact token count request timed out"
            );
            return None;
        }
    };
    cache.insert(cache_key, tokens);
    Some(tokens)
}

#[path = "token_count_engine.rs"]
mod engine;

#[cfg(test)]
#[path = "token_count_tests.rs"]
mod tests;
