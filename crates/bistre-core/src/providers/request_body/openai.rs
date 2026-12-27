//! `OpenAI` Responses API and `OpenAI`-compatible Chat Completions request body builders.

use std::collections::HashMap;
use std::path::Path;

use bistre_protocol::{GenerationParams, NodeRecord, ProviderDialect, ReasoningEffort};
use serde_json::{Value, json};

use super::{append_reply_prefill, chain_skip, insert_sampling_params, put, service_tier_wire};
use crate::media_wire::PickWire;
use crate::providers::StreamRequestOptions;
use crate::registry::Modality;

pub(super) fn is_official_openai_base(base: &str) -> bool {
    crate::url_parse::Url::parse(base).is_ok_and(|u| {
        u.host_str()
            .is_some_and(|h| h.eq_ignore_ascii_case("api.openai.com"))
    })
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

fn apply_openai_responses_controls(
    obj: &mut serde_json::Map<String, Value>,
    gen_params: &GenerationParams,
    store: bool,
    options: &StreamRequestOptions<'_>,
) {
    if store && let Some(prev_id) = options.previous_server_id {
        put(obj, "previous_response_id", prev_id);
    }
    if options.disable_prompt_cache {
        // Explicit mode with no breakpoints disables automatic cache writes on one-off utility calls.
        put(obj, "prompt_cache_options", json!({ "mode": "explicit" }));
    } else if !options.private_requests
        && let Some(ctx) = options.replay_ctx
    {
        put(obj, "prompt_cache_key", ctx.openai_prompt_cache_key());
    }
    insert_sampling_params(obj, gen_params, Some("max_output_tokens"), "top_p");
    if let Some(effort) = openai_effort(&gen_params.reasoning_effort) {
        put(
            obj,
            "reasoning",
            json!({ "effort": effort, "summary": "auto" }),
        );
    }
    // Request encrypted reasoning blobs whenever reasoning is not explicitly disabled (including
    // `store: true`) so stateless turns AND Tier-1A -> Tier-1B/1C chain fallbacks stay lossless.
    if gen_params.reasoning_effort != ReasoningEffort::Off {
        put(obj, "include", json!(["reasoning.encrypted_content"]));
    }
    if let Some(tier_str) = service_tier_wire(options.service_tier, "default") {
        put(obj, "service_tier", tier_str);
    }
    if store && options.background_long_decode {
        put(obj, "background", true);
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
    // Newer models append top-level `instructions` after `input`; a `developer` message first
    // in `input` keeps the system prompt inside the cached prefix.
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
            put(&mut obj, "tools", tools);
        }
    }
    put(&mut obj, "model", model);
    put(&mut obj, "input", input);
    put(&mut obj, "stream", true);
    put(&mut obj, "store", store);
    apply_openai_responses_controls(&mut obj, gen_params, store, options);
    Value::Object(obj)
}

fn apply_openrouter_chat_fields(
    obj: &mut serde_json::Map<String, Value>,
    options: &StreamRequestOptions<'_>,
) {
    let provider_pref = if !options.private_requests && options.store {
        json!({ "data_collection": "deny" })
    } else {
        json!({ "data_collection": "deny", "zdr": true })
    };
    put(obj, "provider", provider_pref);
    if !options.disable_prompt_cache {
        put(obj, "cache_control", json!({ "type": "ephemeral" }));
        if !options.private_requests
            && let Some(ctx) = options.replay_ctx
        {
            put(obj, "session_id", ctx.openai_prompt_cache_key());
        }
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
    append_reply_prefill(&mut messages, options.reply_prefill.as_deref());
    let mut obj = serde_json::Map::new();
    if let Some(tools) = options.tools_wire
        && !tools.is_empty()
    {
        put(&mut obj, "tools", tools.to_vec());
    }
    put(&mut obj, "model", model);
    put(&mut obj, "messages", messages);
    put(&mut obj, "stream", true);
    if options.private_requests {
        put(&mut obj, "store", false);
    }
    put(&mut obj, "stream_options", json!({ "include_usage": true }));
    if openrouter {
        apply_openrouter_chat_fields(&mut obj, options);
    }
    if let Some(out) = crate::media_wire::chat_output_fields(options.media_out, true, options.voice)
    {
        put(&mut obj, "modalities", out.modalities);
        if let Some(audio) = out.audio
            && let Ok(val) = serde_json::to_value(audio)
        {
            put(&mut obj, "audio", val);
        }
    }
    // OpenRouter rejects requests containing both `reasoning` (e.g. from extra_body_fields) and
    // `reasoning_effort` with HTTP 400.
    let extra_has_reasoning = options
        .extra_body_fields
        .as_ref()
        .is_some_and(|m| m.contains_key("reasoning"));
    if !extra_has_reasoning && let Some(effort) = openai_effort(&gen_params.reasoning_effort) {
        put(&mut obj, "reasoning_effort", effort);
    }
    insert_sampling_params(&mut obj, gen_params, Some("max_tokens"), "top_p");
    if openrouter
        && options.media_out.contains(Modality::Image)
        && let Some(fields) = options.media_pick.image_wire_fields(PickWire::ChatImage)
        && let Ok(val) = serde_json::to_value(fields)
    {
        put(&mut obj, "image_config", val);
    }
    Value::Object(obj)
}
