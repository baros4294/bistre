//! Request bodies and headers for each API format (split out of `providers.rs`).

use crate::media_wire::PickWire;
use crate::providers::{StreamRequestOptions, WireRequest};
use crate::registry::Modality;
use bistre_protocol::{GenerationParams, NodeRecord, ProviderDialect, ReasoningEffort};
use reqwest::header::{ACCEPT, CONTENT_TYPE, HeaderMap, HeaderValue};
use serde_json::{Value, json};
use std::collections::HashMap;
use std::path::Path;

pub(crate) fn milli_to_json_number(milli: u32) -> Value {
    let whole = milli / 1000;
    let frac = milli % 1000;
    let text = format!("{whole}.{frac:03}");
    serde_json::from_str::<Value>(&text).unwrap_or_else(|_| Value::from(whole))
}

pub(crate) fn stream_headers(
    dialect: ProviderDialect,
    url: &str,
    options: &StreamRequestOptions<'_>,
) -> HeaderMap {
    let mut headers = HeaderMap::new();
    headers.insert(CONTENT_TYPE, HeaderValue::from_static("application/json"));
    headers.insert(ACCEPT, HeaderValue::from_static("text/event-stream"));
    if dialect == ProviderDialect::Anthropic {
        let use_legacy = options
            .cached_caps
            .contains(&crate::capability_cache::CachedCapability::NoAnthropicApiVersion2026);
        let ver = if use_legacy {
            bistre_protocol::dialect::ANTHROPIC_API_VERSION_LEGACY
        } else {
            bistre_protocol::dialect::ANTHROPIC_API_VERSION
        };
        headers.insert("anthropic-version", HeaderValue::from_static(ver));
        if !options.anthropic_beta_headers.is_empty()
            && let Ok(val) = HeaderValue::from_str(&options.anthropic_beta_headers.join(","))
        {
            headers.insert("anthropic-beta", val);
        }
    } else if dialect == ProviderDialect::GoogleGemini
        && url.contains("/interactions")
        && !options
            .cached_caps
            .contains(&crate::capability_cache::CachedCapability::NoGeminiApiRevision)
    {
        headers.insert(
            "Api-Revision",
            HeaderValue::from_static(bistre_protocol::dialect::GEMINI_API_REVISION),
        );
    } else if dialect == ProviderDialect::CustomOpenAi
        && bistre_protocol::dialect::is_openrouter_base(url)
        && let Some(ctx) = options.replay_ctx
        && let Ok(val) = HeaderValue::from_str(&ctx.openai_prompt_cache_key())
    {
        headers.insert("x-session-id", val);
    }
    // Already validated at the boundary (`custom_headers::parse_custom_headers`): never a
    // reserved, credential, or malformed header.
    for h in &options.extra_headers {
        headers.insert(h.name().clone(), h.value().clone());
    }
    headers
}

/// Wraps a JSON body as a credential-free streaming POST. Bodies serialize with `tools` first
/// (when active) for deterministic prompt-cache prefix stability (Spec 02).
pub(crate) fn wire(
    dialect: ProviderDialect,
    url: String,
    mut body: Value,
    options: &StreamRequestOptions<'_>,
    fallback: Option<Box<WireRequest>>,
) -> WireRequest {
    if let (Some(extra), Some(obj)) = (&options.extra_body_fields, body.as_object_mut()) {
        for (k, v) in extra {
            if !matches!(k.as_str(), "stream" | "messages" | "input" | "contents") {
                obj.insert(k.clone(), v.clone());
            }
        }
    }
    if !options.cached_caps.is_empty() {
        let _applied =
            crate::capability_cache::apply_cached_capabilities(&options.cached_caps, &mut body);
    }
    let headers = stream_headers(dialect, &url, options);
    WireRequest {
        dialect,
        method: reqwest::Method::POST,
        url,
        headers,
        body: Some(body),
        auth: options.auth_mode,
        fallback,
    }
}

/// Dialect-specific streaming request (credential-free).
#[cfg(test)]
pub(crate) fn build_stream_request(
    dialect: ProviderDialect,
    base: &str,
    model: &str,
    system_prompt: &str,
    history: &[NodeRecord],
    gen_params: GenerationParams,
    store: bool,
) -> WireRequest {
    let opts = StreamRequestOptions::default();
    build_stream_request_full(
        dialect,
        base,
        model,
        system_prompt,
        history,
        gen_params,
        store,
        None,
        &HashMap::new(),
        &opts,
    )
}

fn is_official_openai_base(base: &str) -> bool {
    reqwest::Url::parse(base)
        .ok()
        .and_then(|u| {
            u.host_str()
                .map(|h| h.eq_ignore_ascii_case("api.openai.com"))
        })
        .unwrap_or(false)
}

/// Full dialect-specific streaming request builder with replay context, tools, caching, and options.
#[expect(
    clippy::too_many_arguments,
    clippy::needless_pass_by_value,
    reason = "Explicit immutable parameters keep wire serialization pure and preserve the public signature."
)]
pub(crate) fn build_stream_request_full<S: std::hash::BuildHasher>(
    dialect: ProviderDialect,
    base: &str,
    model: &str,
    system_prompt: &str,
    history: &[NodeRecord],
    gen_params: GenerationParams,
    store: bool,
    data_dir: Option<&Path>,
    gemini_uris: &HashMap<String, String, S>,
    options: &StreamRequestOptions<'_>,
) -> WireRequest {
    let base = dialect.api_root(base);
    let endpoint = format!(
        "{base}{}",
        options
            .endpoint_path
            .unwrap_or_else(|| dialect.default_endpoint_path())
    );
    match dialect {
        ProviderDialect::OpenAi => {
            let fallback = (!options.disable_legacy_fallback && !is_official_openai_base(base))
                .then(|| {
                    Box::new(wire(
                        ProviderDialect::CustomOpenAi,
                        format!("{base}/chat/completions"),
                        openai_compat_chat_body(
                            model,
                            system_prompt,
                            history,
                            &gen_params,
                            data_dir,
                            options,
                            bistre_protocol::dialect::is_openrouter_base(base),
                        ),
                        options,
                        None,
                    ))
                });
            wire(
                dialect,
                endpoint,
                openai_responses_body(
                    model,
                    system_prompt,
                    history,
                    &gen_params,
                    store,
                    data_dir,
                    gemini_uris,
                    options,
                ),
                options,
                fallback,
            )
        }
        ProviderDialect::GoogleGemini => {
            let clean_model = model.strip_prefix("models/").unwrap_or(model);
            let fallback = (!options.disable_legacy_fallback).then(|| {
                Box::new(wire(
                    dialect,
                    format!("{base}/v1beta/models/{clean_model}:streamGenerateContent?alt=sse"),
                    gemini_generate_content_body(
                        system_prompt,
                        history,
                        &gen_params,
                        data_dir,
                        gemini_uris,
                        options,
                    ),
                    options,
                    None,
                ))
            });
            wire(
                dialect,
                endpoint,
                gemini_interactions_body(
                    model,
                    system_prompt,
                    history,
                    &gen_params,
                    store,
                    data_dir,
                    gemini_uris,
                    options,
                ),
                options,
                fallback,
            )
        }
        ProviderDialect::Anthropic => wire(
            dialect,
            endpoint,
            anthropic_messages_body(
                model,
                system_prompt,
                history,
                &gen_params,
                data_dir,
                gemini_uris,
                options,
            ),
            options,
            None,
        ),
        ProviderDialect::CustomOpenAi => wire(
            dialect,
            endpoint,
            openai_compat_chat_body(
                model,
                system_prompt,
                history,
                &gen_params,
                data_dir,
                options,
                bistre_protocol::dialect::is_openrouter_base(base),
            ),
            options,
            None,
        ),
    }
}

/// How many history nodes a chained request leaves out (the server holds them).
pub(crate) const fn chain_skip(store: bool, options: &StreamRequestOptions<'_>) -> usize {
    if store && options.previous_server_id.is_some() {
        options.chain_first_new_index
    } else {
        0
    }
}

#[expect(
    clippy::too_many_arguments,
    reason = "Explicit immutable parameters keep wire serialization pure and testable."
)]
pub(crate) fn openai_responses_body<S: std::hash::BuildHasher>(
    model: &str,
    system_prompt: &str,
    history: &[NodeRecord],
    gen_params: &GenerationParams,
    store: bool,
    data_dir: Option<&Path>,
    remote_refs: &HashMap<String, String, S>,
    options: &StreamRequestOptions<'_>,
) -> Value {
    let base_tools = options.tools_wire.unwrap_or(&[]);
    let has_tools = !base_tools.is_empty() || options.paid_tools.any();
    let keep_wire_tools =
        !options.flatten_tool_history || has_tools || options.previous_server_id.is_some();
    let mut input = crate::wire_history::build_openai_responses_input_with_opts(
        history,
        data_dir,
        remote_refs,
        options.replay_ctx,
        chain_skip(store, options),
        options.reads,
        keep_wire_tools,
    );
    crate::wire_history::append_transient_images(
        ProviderDialect::OpenAi,
        &mut input,
        options.transient_images_b64,
    );
    // Newer models append top-level
    // `instructions` after `input`; a `developer` message first in `input` keeps the system
    // prompt inside the cached prefix.
    // A chained request already has it in the stored conversation (prompt-caching guide).
    let chained = store && options.previous_server_id.is_some();
    if !system_prompt.trim().is_empty() && !chained {
        input.insert(
            0,
            serde_json::json!({ "role": "developer", "content": system_prompt }),
        );
    }
    let mut obj = serde_json::Map::new();
    // Serialize `tools` FIRST for prompt-cache prefix stability (Spec 02).
    if has_tools {
        let tools = crate::paid_tools::with_paid_tools(
            ProviderDialect::OpenAi,
            options.paid_tools,
            base_tools.to_vec(),
        );
        if !tools.is_empty() {
            obj.insert("tools".to_owned(), Value::Array(tools));
        }
    }
    obj.insert("model".to_owned(), Value::String(model.to_owned()));
    obj.insert("input".to_owned(), Value::Array(input));
    obj.insert("stream".to_owned(), Value::Bool(true));
    obj.insert("store".to_owned(), Value::Bool(store));
    if store && let Some(prev_id) = options.previous_server_id {
        obj.insert(
            "previous_response_id".to_owned(),
            Value::String(prev_id.to_owned()),
        );
    }
    if options.disable_prompt_cache {
        // Explicit mode with no breakpoints disables automatic cache writes on one-off utility calls.
        obj.insert(
            "prompt_cache_options".to_owned(),
            json!({ "mode": "explicit" }),
        );
    } else if let Some(ctx) = options.replay_ctx {
        obj.insert(
            "prompt_cache_key".to_owned(),
            Value::String(ctx.openai_prompt_cache_key()),
        );
    }
    if let Some(t) = gen_params.temperature_milli {
        obj.insert("temperature".to_owned(), milli_to_json_number(t));
    }
    if let Some(max_tok) = gen_params.max_output_tokens {
        obj.insert("max_output_tokens".to_owned(), Value::from(max_tok));
    }
    if let Some(p) = gen_params.top_p_milli {
        obj.insert("top_p".to_owned(), milli_to_json_number(p));
    }
    if let Some(effort) = openai_effort(&gen_params.reasoning_effort) {
        obj.insert(
            "reasoning".to_owned(),
            json!({ "effort": effort, "summary": "auto" }),
        );
    }
    // Under stateless `store: false`, request encrypted reasoning blobs whenever reasoning is
    // not explicitly disabled (including `Adaptive`) so stateless multi-turn reasoning and
    // tool continuity stay intact by default.
    if !store && gen_params.reasoning_effort != ReasoningEffort::Off {
        obj.insert("include".to_owned(), json!(["reasoning.encrypted_content"]));
    }
    match options.service_tier {
        bistre_protocol::ServiceTier::Auto => {}
        bistre_protocol::ServiceTier::Standard => {
            obj.insert("service_tier".to_owned(), json!("default"));
        }
        bistre_protocol::ServiceTier::Flex => {
            obj.insert("service_tier".to_owned(), json!("flex"));
        }
        bistre_protocol::ServiceTier::Priority | bistre_protocol::ServiceTier::Fast => {
            obj.insert("service_tier".to_owned(), json!("priority"));
        }
    }
    if store && options.background_long_decode {
        obj.insert("background".to_owned(), Value::Bool(true));
    }
    Value::Object(obj)
}

/// `OpenAI` `reasoning.effort` / `reasoning_effort` value.
/// `Adaptive` and `Off` omit the field so models use their native default without 400s on
/// always-thinking models; explicit and custom values pass verbatim.
pub(crate) fn openai_effort(effort: &ReasoningEffort) -> Option<&str> {
    match effort {
        ReasoningEffort::Adaptive | ReasoningEffort::Off => None,
        other => Some(other.as_str()),
    }
}

/// Gemini thinking configuration: either a dynamic summary request, a level string, or an
/// integer token budget.
enum GeminiThinking<'a> {
    Omit,
    Dynamic,
    Level(&'a str),
    Budget(u32),
}

fn gemini_thinking(
    effort: &ReasoningEffort,
    model_supports_reasoning: Option<bool>,
) -> GeminiThinking<'_> {
    match effort {
        ReasoningEffort::Off => GeminiThinking::Omit,
        ReasoningEffort::Adaptive => {
            if model_supports_reasoning == Some(false) {
                GeminiThinking::Omit
            } else {
                GeminiThinking::Dynamic
            }
        }
        other => {
            if let Some(budget) = other.budget_tokens() {
                GeminiThinking::Budget(budget)
            } else {
                GeminiThinking::Level(other.as_str())
            }
        }
    }
}

#[expect(
    clippy::too_many_arguments,
    reason = "Explicit immutable parameters keep wire serialization pure and testable."
)]
pub(crate) fn gemini_interactions_body<S: std::hash::BuildHasher>(
    model: &str,
    system_prompt: &str,
    history: &[NodeRecord],
    gen_params: &GenerationParams,
    store: bool,
    data_dir: Option<&Path>,
    gemini_uris: &HashMap<String, String, S>,
    options: &StreamRequestOptions<'_>,
) -> Value {
    let base_tools = options.tools_wire.unwrap_or(&[]);
    let has_tools = !base_tools.is_empty() || options.provider_tools || options.paid_tools.any();
    let keep_wire_tools =
        !options.flatten_tool_history || has_tools || options.previous_server_id.is_some();
    let mut turns = crate::wire_history_gemini::build_gemini_interactions_input_with_opts(
        history,
        data_dir,
        gemini_uris,
        options.replay_ctx,
        chain_skip(store, options),
        options.reads,
        keep_wire_tools,
    );
    crate::wire_history::append_transient_images(
        ProviderDialect::GoogleGemini,
        &mut turns,
        options.transient_images_b64,
    );
    let mut obj = serde_json::Map::new();
    if has_tools {
        let mut all = crate::paid_tools::with_paid_tools(
            ProviderDialect::GoogleGemini,
            options.paid_tools,
            base_tools.to_vec(),
        );
        if options.provider_tools {
            all.extend(provider_tools(ProviderDialect::GoogleGemini));
        }
        if !all.is_empty() {
            obj.insert("tools".to_owned(), Value::Array(all));
        }
    }
    let clean_model = model.strip_prefix("models/").unwrap_or(model);
    obj.insert("model".to_owned(), Value::String(clean_model.to_owned()));
    if !system_prompt.trim().is_empty() {
        obj.insert(
            "system_instruction".to_owned(),
            Value::String(system_prompt.to_owned()),
        );
    }
    obj.insert("input".to_owned(), Value::Array(turns));
    obj.insert("stream".to_owned(), Value::Bool(true));
    obj.insert("store".to_owned(), Value::Bool(store));
    if store && let Some(prev_id) = options.previous_server_id {
        obj.insert(
            "previous_interaction_id".to_owned(),
            Value::String(prev_id.to_owned()),
        );
    }
    if store && options.background_long_decode {
        obj.insert("background".to_owned(), Value::Bool(true));
    }
    match options.service_tier {
        bistre_protocol::ServiceTier::Auto => {}
        bistre_protocol::ServiceTier::Standard => {
            obj.insert("service_tier".to_owned(), json!("standard"));
        }
        bistre_protocol::ServiceTier::Flex => {
            obj.insert("service_tier".to_owned(), json!("flex"));
        }
        bistre_protocol::ServiceTier::Priority | bistre_protocol::ServiceTier::Fast => {
            obj.insert("service_tier".to_owned(), json!("priority"));
        }
    }
    let mut gen_cfg = serde_json::Map::new();
    if let Some(t) = gen_params.temperature_milli {
        gen_cfg.insert("temperature".to_owned(), milli_to_json_number(t));
    }
    if let Some(max_tok) = gen_params.max_output_tokens {
        gen_cfg.insert("max_output_tokens".to_owned(), Value::from(max_tok));
    }
    if let Some(p) = gen_params.top_p_milli {
        gen_cfg.insert("top_p".to_owned(), milli_to_json_number(p));
    }
    match gemini_thinking(
        &gen_params.reasoning_effort,
        options.model_supports_reasoning,
    ) {
        GeminiThinking::Omit => {}
        GeminiThinking::Dynamic => {
            gen_cfg.insert("thinking_summaries".to_owned(), Value::from("auto"));
        }
        GeminiThinking::Level(level) => {
            gen_cfg.insert("thinking_level".to_owned(), Value::from(level));
            gen_cfg.insert("thinking_summaries".to_owned(), Value::from("auto"));
        }
        GeminiThinking::Budget(budget) => {
            gen_cfg.insert("thinking_budget".to_owned(), Value::from(budget));
            gen_cfg.insert("thinking_summaries".to_owned(), Value::from("auto"));
        }
    }
    if !gen_cfg.is_empty() {
        obj.insert("generation_config".to_owned(), Value::Object(gen_cfg));
    }
    let mut body = Value::Object(obj);
    if options.media_out.contains(Modality::Image) {
        options.media_pick.apply(PickWire::GeminiImage, &mut body);
    }
    body
}

pub(crate) fn gemini_generate_content_body<S: std::hash::BuildHasher>(
    system_prompt: &str,
    history: &[NodeRecord],
    gen_params: &GenerationParams,
    data_dir: Option<&Path>,
    gemini_uris: &HashMap<String, String, S>,
    options: &StreamRequestOptions<'_>,
) -> Value {
    let base_tools = options.tools_wire.unwrap_or(&[]);
    let has_tools = !base_tools.is_empty() || options.provider_tools || options.paid_tools.any();
    let keep_wire_tools = !options.flatten_tool_history || has_tools;
    let mut contents = crate::wire_history_gemini::build_gemini_generate_contents_with_opts(
        history,
        data_dir,
        gemini_uris,
        options.replay_ctx,
        options.reads,
        keep_wire_tools,
    );
    crate::wire_history::append_transient_images_gemini_gc(
        &mut contents,
        options.transient_images_b64,
    );
    let mut obj = serde_json::Map::new();
    if has_tools {
        let gc_tools = crate::wire_history_gemini::gemini_generate_content_tools(
            base_tools,
            options.paid_tools.search,
            options.provider_tools,
        );
        if !gc_tools.is_empty() {
            obj.insert("tools".to_owned(), Value::Array(gc_tools));
        }
    }
    if !system_prompt.trim().is_empty() {
        obj.insert(
            "systemInstruction".to_owned(),
            json!({ "parts": [{ "text": system_prompt }] }),
        );
    }
    obj.insert("contents".to_owned(), Value::Array(contents));
    let mut gen_cfg = serde_json::Map::new();
    if let Some(t) = gen_params.temperature_milli {
        gen_cfg.insert("temperature".to_owned(), milli_to_json_number(t));
    }
    if let Some(max_tok) = gen_params.max_output_tokens {
        gen_cfg.insert("maxOutputTokens".to_owned(), Value::from(max_tok));
    }
    if let Some(p) = gen_params.top_p_milli {
        gen_cfg.insert("topP".to_owned(), milli_to_json_number(p));
    }
    match gemini_thinking(
        &gen_params.reasoning_effort,
        options.model_supports_reasoning,
    ) {
        GeminiThinking::Omit => {}
        GeminiThinking::Dynamic => {
            gen_cfg.insert(
                "thinkingConfig".to_owned(),
                json!({ "includeThoughts": true }),
            );
        }
        GeminiThinking::Level(level) => {
            gen_cfg.insert(
                "thinkingConfig".to_owned(),
                json!({
                    "includeThoughts": true,
                    "thinkingLevel": level.to_ascii_uppercase(),
                }),
            );
        }
        GeminiThinking::Budget(budget) => {
            gen_cfg.insert(
                "thinkingConfig".to_owned(),
                json!({
                    "includeThoughts": true,
                    "thinkingBudget": budget,
                }),
            );
        }
    }
    if let Some(tier_str) = match options.service_tier {
        bistre_protocol::ServiceTier::Auto => None,
        bistre_protocol::ServiceTier::Standard => Some("standard"),
        bistre_protocol::ServiceTier::Flex => Some("flex"),
        bistre_protocol::ServiceTier::Priority | bistre_protocol::ServiceTier::Fast => {
            Some("priority")
        }
    } {
        obj.insert("serviceTier".to_owned(), json!(tier_str));
    }
    if !gen_cfg.is_empty() {
        obj.insert("generationConfig".to_owned(), Value::Object(gen_cfg));
    }
    let mut body = Value::Object(obj);
    if options.media_out.contains(Modality::Image) {
        options
            .media_pick
            .apply(PickWire::GeminiContentImage, &mut body);
    }
    body
}

/// Anthropic's link reader and code runner (wire-protocol versions). With this `web_fetch`
/// version in the request, code execution has no charge beyond tokens.
const ANTHROPIC_WEB_FETCH: &str = "web_fetch_20260318";
const ANTHROPIC_CODE_EXECUTION: &str = "code_execution_20260521";

/// Most links Anthropic's `web_fetch` reads in one request, and the most tokens each one
/// adds.
const MAX_PROVIDER_FETCHES: u32 = 5;
const MAX_PROVIDER_FETCH_TOKENS: u32 = 20_000;

/// The provider's own tools that cost nothing beyond tokens, for the dialects that have
/// them: Gemini Interactions reads links and runs Python; Anthropic Messages fetches links
/// and runs code. A provider or model that rejects them gets them stripped by the HTTP 400
/// heal (`Http400Heal::StripBuiltinTools`), and Bistre's own `web_fetch` and `web_search`
/// cover every other provider.
fn provider_tools(dialect: ProviderDialect) -> Vec<Value> {
    match dialect {
        ProviderDialect::GoogleGemini => vec![
            json!({ "type": "url_context" }),
            json!({ "type": "code_execution" }),
        ],
        ProviderDialect::Anthropic => vec![
            json!({
                "type": ANTHROPIC_WEB_FETCH,
                "name": "web_fetch",
                "max_uses": MAX_PROVIDER_FETCHES,
                "max_content_tokens": MAX_PROVIDER_FETCH_TOKENS,
            }),
            json!({ "type": ANTHROPIC_CODE_EXECUTION, "name": "code_execution" }),
        ],
        _ => Vec::new(),
    }
}

pub(crate) fn anthropic_cache_control(cache_1h: bool) -> Value {
    if cache_1h {
        json!({ "type": "ephemeral", "ttl": "1h" })
    } else {
        json!({ "type": "ephemeral" })
    }
}

pub(crate) fn anthropic_messages_body<S: std::hash::BuildHasher>(
    model: &str,
    system_prompt: &str,
    history: &[NodeRecord],
    gen_params: &GenerationParams,
    data_dir: Option<&Path>,
    remote_refs: &HashMap<String, String, S>,
    options: &StreamRequestOptions<'_>,
) -> Value {
    let has_tools = !options.tools_wire.unwrap_or(&[]).is_empty()
        || options.provider_tools
        || options.paid_tools.any();
    let keep_wire_tools = !options.flatten_tool_history || has_tools;
    let mut messages = crate::wire_history::build_anthropic_messages_with_opts(
        history,
        data_dir,
        remote_refs,
        options.replay_ctx,
        options.reads,
        keep_wire_tools,
    );
    crate::wire_history::append_transient_images(
        ProviderDialect::Anthropic,
        &mut messages,
        options.transient_images_b64,
    );
    if let Some(prefill) = options.reply_prefill.as_deref().map(str::trim_end)
        && !prefill.trim().is_empty()
    {
        messages.push(json!({ "role": "assistant", "content": prefill }));
    }
    let thinking_active = match &gen_params.reasoning_effort {
        ReasoningEffort::Off => false,
        ReasoningEffort::Adaptive => options.model_supports_reasoning != Some(false),
        _ => true,
    };
    let default_max_tokens = if thinking_active { 16_384 } else { 4_096 };
    let mut max_tokens = gen_params.max_output_tokens.unwrap_or(default_max_tokens);
    if let Some(budget) = gen_params.reasoning_effort.budget_tokens() {
        max_tokens = max_tokens.max(budget.saturating_add(1_024));
    }
    let cc = anthropic_cache_control(options.anthropic_cache_1h);

    let mut obj = serde_json::Map::new();
    let base_tools = options.tools_wire.unwrap_or(&[]);
    if !base_tools.is_empty() || options.provider_tools || options.paid_tools.any() {
        // The provider's `web_fetch` takes the name of Bistre's, which a request may hold
        // once; its tools go first so the cache mark stays on the last of Bistre's.
        let mut t_arr = if options.provider_tools {
            provider_tools(ProviderDialect::Anthropic)
        } else {
            Vec::new()
        };
        t_arr.extend(crate::paid_tools::with_paid_tools(
            ProviderDialect::Anthropic,
            options.paid_tools,
            base_tools
                .iter()
                .filter(|t| {
                    !options.provider_tools
                        || t.get("name").and_then(Value::as_str) != Some("web_fetch")
                })
                .cloned()
                .collect(),
        ));
        if !t_arr.is_empty() {
            if !options.disable_prompt_cache
                && let Some(last) = t_arr.last_mut().and_then(Value::as_object_mut)
            {
                last.insert("cache_control".to_owned(), cc.clone());
            }
            obj.insert("tools".to_owned(), Value::Array(t_arr));
        }
    }
    obj.insert("model".to_owned(), Value::String(model.to_owned()));
    obj.insert("max_tokens".to_owned(), Value::from(max_tokens));
    // Default 5-minute ephemeral prompt caching (1.25x write / 0.1x read); omitted on one-off
    // utility calls and automatically downgraded/stripped if a proxy rejects top-level `cache_control`.
    if !options.disable_prompt_cache {
        obj.insert("cache_control".to_owned(), cc.clone());
    }
    if !system_prompt.trim().is_empty() {
        let sys_block = if options.disable_prompt_cache {
            json!([{ "type": "text", "text": system_prompt }])
        } else {
            json!([{ "type": "text", "text": system_prompt, "cache_control": cc }])
        };
        obj.insert("system".to_owned(), sys_block);
    }
    obj.insert("messages".to_owned(), Value::Array(messages));
    obj.insert("stream".to_owned(), Value::Bool(true));
    if options.anthropic_server_compaction
        && history.len() >= 8
        && history
            .iter()
            .any(|n| n.role == bistre_protocol::NodeRole::Tool)
    {
        obj.insert(
            "context_management".to_owned(),
            json!({
                "edits": [
                    { "type": "clear_tool_uses_20250919" }
                ]
            }),
        );
    }
    apply_anthropic_thinking_and_tier(&mut obj, gen_params, options);
    Value::Object(obj)
}

fn apply_anthropic_thinking_and_tier(
    obj: &mut serde_json::Map<String, Value>,
    gen_params: &GenerationParams,
    options: &StreamRequestOptions<'_>,
) {
    let emit_thinking = match &gen_params.reasoning_effort {
        ReasoningEffort::Off => false,
        ReasoningEffort::Adaptive => options.model_supports_reasoning != Some(false),
        _ => true,
    };
    // Anthropic API 2026-10-21 removes `temperature` and `top_p` on all models (400 error even
    // at defaults); emit them only when running on legacy `2023-06-01` with thinking off.
    let legacy_api = options
        .cached_caps
        .contains(&crate::capability_cache::CachedCapability::NoAnthropicApiVersion2026);
    if legacy_api && !emit_thinking {
        if let Some(t) = gen_params.temperature_milli {
            obj.insert("temperature".to_owned(), milli_to_json_number(t));
        }
        if let Some(p) = gen_params.top_p_milli {
            obj.insert("top_p".to_owned(), milli_to_json_number(p));
        }
    }
    match &gen_params.reasoning_effort {
        // Omit `thinking` for `Off` instead of sending `{"type":"disabled"}` (rejected with 400
        // on newer always-thinking models).
        ReasoningEffort::Off => {}
        ReasoningEffort::Adaptive => {
            if options.model_supports_reasoning != Some(false) {
                obj.insert(
                    "thinking".to_owned(),
                    json!({ "type": "adaptive", "display": "summarized" }),
                );
            }
        }
        effort => {
            if let Some(budget) = effort.budget_tokens() {
                obj.insert(
                    "thinking".to_owned(),
                    json!({ "type": "enabled", "budget_tokens": budget }),
                );
            } else {
                obj.insert(
                    "thinking".to_owned(),
                    json!({ "type": "adaptive", "display": "summarized" }),
                );
                obj.insert(
                    "output_config".to_owned(),
                    json!({ "effort": effort.as_str() }),
                );
            }
        }
    }
    match options.service_tier {
        bistre_protocol::ServiceTier::Auto | bistre_protocol::ServiceTier::Flex => {}
        bistre_protocol::ServiceTier::Standard => {
            obj.insert("service_tier".to_owned(), json!("standard_only"));
        }
        bistre_protocol::ServiceTier::Priority | bistre_protocol::ServiceTier::Fast => {
            obj.insert("service_tier".to_owned(), json!("auto"));
            obj.insert("speed".to_owned(), json!("fast"));
        }
    }
}

/// `OpenRouter` routing preference: deny data collection everywhere, and request zero data
/// retention (`zdr: true`) when `store == false` (`Private requests` on).
fn openrouter_privacy_preference(store: bool) -> Value {
    if store {
        json!({ "data_collection": "deny" })
    } else {
        json!({ "data_collection": "deny", "zdr": true })
    }
}

/// An `OpenAI`-compatible Chat Completions body; `openrouter` adds the `OpenRouter`-only fields
/// (`provider` and replayed `reasoning_details`), which no other target ever gets.
pub(crate) fn openai_compat_chat_body(
    model: &str,
    system_prompt: &str,
    history: &[NodeRecord],
    gen_params: &GenerationParams,
    data_dir: Option<&Path>,
    options: &StreamRequestOptions<'_>,
    openrouter: bool,
) -> Value {
    let has_tools = options.tools_wire.is_some_and(|t| !t.is_empty());
    let keep_wire_tools = !options.flatten_tool_history || has_tools;
    let mut messages = Vec::new();
    if !system_prompt.trim().is_empty() {
        messages.push(json!({ "role": "system", "content": system_prompt }));
    }
    messages.extend(crate::wire_history::build_openai_compat_messages_with_opts(
        history,
        data_dir,
        options.replay_ctx,
        openrouter,
        options.reads,
        keep_wire_tools,
    ));
    crate::wire_history::append_transient_images(
        ProviderDialect::CustomOpenAi,
        &mut messages,
        options.transient_images_b64,
    );
    if let Some(prefill) = options.reply_prefill.as_deref().map(str::trim_end)
        && !prefill.trim().is_empty()
    {
        messages.push(json!({ "role": "assistant", "content": prefill }));
    }
    let mut obj = serde_json::Map::new();
    if let Some(tools) = options.tools_wire
        && !tools.is_empty()
    {
        obj.insert("tools".to_owned(), Value::Array(tools.to_vec()));
    }
    obj.insert("model".to_owned(), Value::String(model.to_owned()));
    obj.insert("messages".to_owned(), Value::Array(messages));
    obj.insert("stream".to_owned(), Value::Bool(true));
    obj.insert(
        "stream_options".to_owned(),
        json!({ "include_usage": true }),
    );
    if openrouter {
        obj.insert(
            "provider".to_owned(),
            openrouter_privacy_preference(options.store),
        );
        if !options.disable_prompt_cache {
            obj.insert("cache_control".to_owned(), json!({ "type": "ephemeral" }));
            if let Some(ctx) = options.replay_ctx {
                obj.insert(
                    "session_id".to_owned(),
                    Value::String(ctx.openai_prompt_cache_key()),
                );
            }
        }
    }
    for (key, value) in
        crate::media_wire::chat_output_fields(options.media_out, true, options.voice)
    {
        obj.insert(key.to_owned(), value);
    }
    // OpenRouter rejects requests containing both `reasoning` (e.g. from extra_body_fields) and
    // `reasoning_effort` with HTTP 400.
    let extra_has_reasoning = options
        .extra_body_fields
        .as_ref()
        .is_some_and(|m| m.contains_key("reasoning"));
    if !extra_has_reasoning && let Some(effort) = openai_effort(&gen_params.reasoning_effort) {
        obj.insert("reasoning_effort".to_owned(), Value::from(effort));
    }
    if let Some(t) = gen_params.temperature_milli {
        obj.insert("temperature".to_owned(), milli_to_json_number(t));
    }
    if let Some(max_tok) = gen_params.max_output_tokens {
        obj.insert("max_tokens".to_owned(), Value::from(max_tok));
    }
    if let Some(p) = gen_params.top_p_milli {
        obj.insert("top_p".to_owned(), milli_to_json_number(p));
    }
    let mut body = Value::Object(obj);
    if openrouter && options.media_out.contains(Modality::Image) {
        options.media_pick.apply(PickWire::ChatImage, &mut body);
    }
    body
}

#[cfg(test)]
#[path = "request_body_tests.rs"]
mod tests;
