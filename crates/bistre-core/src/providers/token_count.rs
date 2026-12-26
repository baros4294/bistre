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
use http::Method;
use http::header::{ACCEPT, CONTENT_TYPE, HeaderMap, HeaderValue};
use serde_json::Value;

use crate::credentials::{KeyRing, is_key_failover_status};
use crate::http_clients::{HttpClient, HttpResponse};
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
pub(crate) fn build_count_wire_request(
    provider: &ProviderProfile,
    model: &str,
    system_prompt: &str,
    history: &[NodeRecord],
    gen_params: &GenerationParams,
    data_dir: Option<&Path>,
    options: &StreamRequestOptions<'_>,
) -> Option<(WireRequest, TokenCountCacheKey)> {
    let url = count_tokens_url(
        provider.dialect,
        &provider.base_url,
        model,
        options.endpoint_path,
    )?;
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
    let count_body = build_count_tokens_body(provider.dialect, model, &raw_body)?;
    let key = TokenCountCacheKey::from_request(provider.dialect, &provider.id, model, &count_body);
    let wire = WireRequest {
        dialect: provider.dialect,
        method: Method::POST,
        url,
        headers: count_headers(provider.dialect, options),
        body: Some(count_body),
        auth: options.auth_mode,
        allow_insecure_http: options.allow_insecure_http,
        fallback: None,
    };
    Some((wire, key))
}

async fn read_bounded_json(mut resp: HttpResponse) -> Option<Value> {
    let mut buf = Vec::new();
    while buf.len() < MAX_COUNT_RESPONSE_BYTES {
        match resp.chunk().await {
            Ok(Some(chunk)) => buf.extend_from_slice(&chunk),
            Ok(None) => break,
            Err(err) => {
                tracing::debug!(error = %err, "exact token count response read failed");
                return None;
            }
        }
    }
    buf.truncate(MAX_COUNT_RESPONSE_BYTES);
    let Ok(text) = std::str::from_utf8(&buf) else {
        tracing::debug!("exact token count response was not valid UTF-8");
        return None;
    };
    match serde_json::from_str::<Value>(text) {
        Ok(val) => Some(val),
        Err(err) => {
            tracing::debug!(error = %err, "exact token count response JSON parse failed");
            None
        }
    }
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
            let json = read_bounded_json(resp).await?;
            return parse_count_tokens_response(wire.dialect, &json);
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
    let (_, key) = build_count_wire_request(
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
    let (wire, cache_key) = build_count_wire_request(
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

struct CountBranchContext {
    wired: ProviderProfile,
    keys: KeyRing,
    model: String,
    gen_params: GenerationParams,
    prompt: String,
    history: Vec<NodeRecord>,
    tools_wire: Vec<Value>,
    replay: crate::replay_policy::ReplayContext,
    store: bool,
    private_requests: bool,
    adv: crate::provider_prefs::ProviderAdvancedPrefs,
    overrides: crate::provider_prefs::ProviderRequestOverrides,
    reads: Option<crate::registry::ModalitySet>,
    provider_tools: bool,
    paid_tools: crate::paid_tools::PaidTools,
    model_supports_reasoning: Option<bool>,
    model_max_output: Option<u32>,
}

impl crate::InProcessEngine {
    /// Computes the pre-send context breakdown for `(thread_id, leaf_node_id, draft)`,
    /// calibrating totals and pre-send cost against the provider's official token-counting
    /// endpoint when available and falling back to the local script- and syntax-aware estimator.
    pub(crate) async fn context_breakdown_inner(
        &self,
        thread_id: String,
        leaf_node_id: String,
        draft: String,
    ) -> bistre_protocol::BistreResult<crate::ContextBreakdown> {
        let prices = self.pricing().snapshot();
        let key = (
            thread_id.clone(),
            leaf_node_id.clone(),
            self.storage.non_draft_revision(),
        );
        let inv = if let Some(cached) = self.breakdown_cache.get(&key, &prices) {
            cached
        } else {
            let (dir, cache, tid, lid) = (
                self.data_dir.clone(),
                self.breakdown_cache.clone(),
                thread_id.clone(),
                leaf_node_id.clone(),
            );
            let prices_clone = std::sync::Arc::clone(&prices);
            crate::off_worker::off_worker(&self.storage, move |s| {
                let rates = |m: &str| prices_clone.lookup(&crate::registry::CatalogScope::ANY, m);
                let built =
                    std::sync::Arc::new(crate::context_breakdown::build_invariant_breakdown(
                        s,
                        Some(&dir),
                        &tid,
                        &lid,
                        &rates,
                    )?);
                cache.insert(key, prices_clone, std::sync::Arc::clone(&built));
                Ok(built)
            })
            .await?
        };
        let mut breakdown = inv.with_draft(&draft);
        if let Some(exact) = self
            .count_exact_tokens_for_branch(&thread_id, &leaf_node_id, &draft)
            .await
        {
            breakdown.apply_exact_total(exact, &inv.cost_ctx);
        }
        Ok(breakdown)
    }

    fn prepare_count_branch_context(
        &self,
        thread_id: &str,
        leaf_node_id: &str,
        draft: &str,
    ) -> Option<CountBranchContext> {
        let settings = crate::events::ok_or_warn(
            self.storage.load_settings(),
            "exact token count skipped: settings unreadable",
        )?;
        let (thread, assistant) = crate::ok_opt(
            crate::engine::engine_queries::load_thread_context(&self.storage, thread_id),
        )?;
        let (provider, keys, model, gen_params) = crate::ok_opt(self.resolve_execution_target(
            &settings,
            &thread,
            assistant.as_ref(),
            (None, None),
        ))?;
        let adv = crate::provider_prefs::load_provider_advanced(&self.storage, &provider.id);
        let spoken = adv.speaking(&provider);
        count_tokens_url(
            spoken.dialect,
            &spoken.base_url,
            &model,
            adv.endpoint_path.as_deref(),
        )?;
        if spoken.requires_api_key() && keys.is_empty() {
            return None;
        }
        let prices = self.pricing().snapshot();
        let rates = prices.lookup(&crate::registry::CatalogScope::of(&spoken), &model);
        let wired = crate::media_gen::chat_wire_for(spoken, rates.as_ref());
        let overrides = crate::ok_opt(crate::provider_prefs::load_provider_overrides(
            &self.storage,
            &provider.id,
        ))?;
        let reads = rates.as_ref().and_then(|r| r.input_modalities);
        let (history, prompt, catalog) =
            crate::ok_opt(crate::context_breakdown::prepare_inspected_turn(
                &self.storage,
                &settings,
                &thread,
                assistant.as_ref(),
                reads,
                Some(leaf_node_id),
                draft,
            ))?;
        let tools_wire = catalog.wire_tools_for_dialect(wired.dialect);
        let tools_json = catalog.canonical_json();
        let replay = crate::replay_policy::ReplayContext::new(
            wired.dialect,
            &wired.id,
            &model,
            &prompt,
            &tools_json,
            Some(thread_id),
        );
        let store = crate::provider_prefs::stores_on_server(
            settings.provider_stateless_default,
            wired.use_server_state_cache,
        );
        let tools_on = catalog.trust_preset != bistre_protocol::TrustPreset::Off;
        let capped = crate::turn_context::spending_capped(&self.storage, thread_id);
        Some(CountBranchContext {
            provider_tools: crate::turn_context::provider_tools_on(
                &self.storage,
                thread_id,
                &adv,
                tools_on,
            ),
            paid_tools: crate::paid_tools::paid_tools(
                &adv,
                wired.dialect,
                rates.as_ref(),
                tools_on,
                capped,
            ),
            model_supports_reasoning: rates.as_ref().and_then(|r| r.reasoning),
            model_max_output: rates.as_ref().and_then(|r| r.max_output_tokens),
            wired,
            keys,
            model,
            gen_params,
            prompt,
            history,
            tools_wire,
            replay,
            store,
            private_requests: settings.provider_stateless_default,
            adv,
            overrides,
            reads,
        })
    }

    /// Queries the active provider's official pre-send token counting endpoint for a branch +
    /// optional draft (backed by `self.exact_token_cache`). Returns `None` on offline,
    /// unauthenticated, local/custom, or failed requests.
    pub(crate) async fn count_exact_tokens_for_branch(
        &self,
        thread_id: &str,
        leaf_node_id: &str,
        draft: &str,
    ) -> Option<u64> {
        let ctx = self.prepare_count_branch_context(thread_id, leaf_node_id, draft)?;
        let client = crate::ok_opt(self.http_client())?;
        let opts = StreamRequestOptions {
            replay_ctx: Some(&ctx.replay),
            tools_wire: (!ctx.tools_wire.is_empty()).then_some(ctx.tools_wire.as_slice()),
            store: ctx.store,
            private_requests: ctx.private_requests,
            allow_insecure_http: ctx.adv.allow_insecure_http,
            anthropic_cache_1h: ctx.adv.anthropic_cache_1h,
            anthropic_server_compaction: ctx.adv.enable_server_compaction,
            endpoint_path: ctx.adv.endpoint_path.as_deref(),
            auth_mode: ctx.adv.auth_mode,
            extra_headers: ctx.overrides.headers,
            extra_body_fields: ctx.overrides.body_fields,
            reads: ctx.reads,
            provider_tools: ctx.provider_tools,
            paid_tools: ctx.paid_tools,
            model_supports_reasoning: ctx.model_supports_reasoning,
            model_max_output: ctx.model_max_output,
            ..StreamRequestOptions::default()
        };
        count_exact_input_tokens(
            &client,
            &self.exact_token_cache,
            &ctx.wired,
            &ctx.keys,
            &ctx.model,
            &ctx.prompt,
            &ctx.history,
            &ctx.gen_params,
            Some(&self.data_dir),
            &opts,
        )
        .await
    }
}

#[cfg(test)]
#[path = "token_count_tests.rs"]
mod tests;
