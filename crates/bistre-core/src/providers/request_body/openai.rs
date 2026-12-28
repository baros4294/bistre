//! `OpenAI` Responses API and `OpenAI`-compatible Chat Completions typed request body builders.

use std::borrow::Cow;
use std::collections::HashMap;
use std::path::Path;

use bistre_protocol::{GenerationParams, NodeRecord, ProviderDialect, ReasoningEffort};
use serde::Serialize;

use super::{
    MilliNumber, chain_skip, encode_typed_body, has_cap, needs_dom_finalization, service_tier_wire,
    trimmed_reply_prefill,
};
use crate::agent_tools::WireTool;
use crate::capability_cache::CachedCapability;
use crate::context::parsed_history::WireHistoryPrep;
use crate::context::wire_history::{
    OpenAiCompatMessage, OpenAiResponsesItem, append_openai_compat_transient_images,
    append_openai_responses_transient_images, build_openai_compat_messages,
    build_openai_responses_input,
};
use crate::media_wire::{ChatAudioOutputConfig, PickWire};
use crate::paid_tools::{PaidToolWire, is_replaced_by_paid_search, paid_tool_wires};
use crate::privacy_policy::WireBody;
use crate::providers::StreamRequestOptions;
use crate::registry::Modality;
use crate::tool_call_ids::{MAX_TOOL_CALL_ID_LEN, OPENAI_CHAT_MAX_TOOL_CALL_ID_LEN};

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

#[derive(Serialize)]
#[serde(untagged)]
enum OpenAiTool<'a> {
    Paid(PaidToolWire),
    Borrowed(&'a WireTool),
}

#[derive(Serialize)]
struct PromptCacheExplicit {
    mode: &'static str,
}

#[derive(Serialize)]
struct OpenAiReasoningConfig<'a> {
    effort: &'a str,
    summary: &'static str,
}

#[derive(Serialize)]
struct OpenAiResponsesBody<'a> {
    #[serde(skip_serializing_if = "Option::is_none")]
    tools: Option<Vec<OpenAiTool<'a>>>,
    model: &'a str,
    input: Vec<OpenAiResponsesItem<'a>>,
    stream: bool,
    store: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    previous_response_id: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    prompt_cache_options: Option<PromptCacheExplicit>,
    #[serde(skip_serializing_if = "Option::is_none")]
    prompt_cache_key: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    temperature: Option<MilliNumber>,
    #[serde(skip_serializing_if = "Option::is_none")]
    max_output_tokens: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    top_p: Option<MilliNumber>,
    #[serde(skip_serializing_if = "Option::is_none")]
    reasoning: Option<OpenAiReasoningConfig<'a>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    include: Option<[&'static str; 1]>,
    #[serde(skip_serializing_if = "Option::is_none")]
    service_tier: Option<&'static str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    background: Option<bool>,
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
) -> WireBody {
    let base_tools = options.tools_wire.unwrap_or(&[]);
    let has_tools = !base_tools.is_empty() || options.paid_tools.any();
    let keep_wire_tools =
        !options.flatten_tool_history || has_tools || options.previous_server_id.is_some();
    let prep = WireHistoryPrep::new(
        history,
        chain_skip(store, options),
        options.replay_ctx,
        MAX_TOOL_CALL_ID_LEN,
    );
    let mut input = build_openai_responses_input(
        &prep,
        data_dir,
        remote_refs,
        options.replay_ctx,
        options.reads,
        keep_wire_tools,
    );
    append_openai_responses_transient_images(&mut input, options.transient_images_b64);
    // Newer models append top-level `instructions` after `input`; a `developer` message first
    // in `input` keeps the system prompt inside the cached prefix.
    // A chained request already has it in the stored conversation (prompt-caching guide).
    let chained = store && options.previous_server_id.is_some();
    if !system_prompt.trim().is_empty() && !chained {
        input.insert(
            0,
            OpenAiResponsesItem::Message {
                role: "developer",
                content: crate::context::wire_history::OpenAiResponsesContent::Text(Cow::Borrowed(
                    system_prompt,
                )),
            },
        );
    }
    let tools = has_tools.then(|| {
        let mut all = Vec::with_capacity(base_tools.len().saturating_add(2));
        for paid in paid_tool_wires(ProviderDialect::OpenAi, options.paid_tools)
            .into_iter()
            .flatten()
        {
            all.push(OpenAiTool::Paid(paid));
        }
        for tool in base_tools {
            if !is_replaced_by_paid_search(options.paid_tools, tool) {
                all.push(OpenAiTool::Borrowed(tool));
            }
        }
        all
    });
    let tools = tools.filter(|t| !t.is_empty());
    let effective_store = store && !options.private_requests;
    let omit_sampling = has_cap(options, CachedCapability::NoSamplingWithThinking);
    let omit_reasoning = has_cap(options, CachedCapability::NoReasoning);
    let omit_service_tier = has_cap(options, CachedCapability::NoServiceTier);
    let body = OpenAiResponsesBody {
        tools,
        model,
        input,
        stream: true,
        store: effective_store,
        previous_response_id: effective_store
            .then_some(options.previous_server_id)
            .flatten(),
        prompt_cache_options: options
            .disable_prompt_cache
            .then_some(PromptCacheExplicit { mode: "explicit" }),
        prompt_cache_key: (!options.disable_prompt_cache && !options.private_requests)
            .then(|| {
                options
                    .replay_ctx
                    .map(crate::replay_policy::ReplayContext::openai_prompt_cache_key)
            })
            .flatten(),
        temperature: (!omit_sampling)
            .then_some(gen_params.temperature_milli.map(MilliNumber))
            .flatten(),
        max_output_tokens: gen_params.max_output_tokens,
        top_p: (!omit_sampling)
            .then_some(gen_params.top_p_milli.map(MilliNumber))
            .flatten(),
        reasoning: (!omit_reasoning)
            .then(|| openai_effort(&gen_params.reasoning_effort))
            .flatten()
            .map(|effort| OpenAiReasoningConfig {
                effort,
                summary: "auto",
            }),
        include: (gen_params.reasoning_effort != ReasoningEffort::Off)
            .then_some(["reasoning.encrypted_content"]),
        service_tier: (!omit_service_tier)
            .then(|| service_tier_wire(options.service_tier, "default"))
            .flatten(),
        background: (effective_store && options.background_long_decode).then_some(true),
    };
    encode_typed_body(&body, needs_dom_finalization(options))
}

#[derive(Serialize)]
struct StreamOptionsWire {
    include_usage: bool,
}

#[derive(Serialize)]
pub(crate) struct OpenRouterProviderPref {
    pub(crate) data_collection: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) zdr: Option<bool>,
}

#[derive(Serialize)]
struct CacheControlEphemeral {
    #[serde(rename = "type")]
    kind: &'static str,
}

#[derive(Serialize)]
struct OpenAiCompatChatBody<'a> {
    #[serde(skip_serializing_if = "Option::is_none")]
    tools: Option<&'a [WireTool]>,
    model: &'a str,
    messages: Vec<OpenAiCompatMessage<'a>>,
    stream: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    store: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    stream_options: Option<StreamOptionsWire>,
    #[serde(skip_serializing_if = "Option::is_none")]
    provider: Option<OpenRouterProviderPref>,
    #[serde(skip_serializing_if = "Option::is_none")]
    cache_control: Option<CacheControlEphemeral>,
    #[serde(skip_serializing_if = "Option::is_none")]
    session_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    modalities: Option<Vec<&'static str>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    audio: Option<ChatAudioOutputConfig>,
    #[serde(skip_serializing_if = "Option::is_none")]
    reasoning_effort: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    temperature: Option<MilliNumber>,
    #[serde(skip_serializing_if = "Option::is_none")]
    max_tokens: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    max_completion_tokens: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    top_p: Option<MilliNumber>,
    #[serde(skip_serializing_if = "Option::is_none")]
    image_config: Option<crate::media_pick::ImageWireFields<'a>>,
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
) -> WireBody {
    let has_tools = options.tools_wire.is_some_and(|t| !t.is_empty());
    let keep_wire_tools = !options.flatten_tool_history || has_tools;
    let prep = WireHistoryPrep::new(
        history,
        0,
        options.replay_ctx,
        OPENAI_CHAT_MAX_TOOL_CALL_ID_LEN,
    );
    let mut messages = Vec::with_capacity(history.len().saturating_add(2));
    if !system_prompt.trim().is_empty() {
        messages.push(OpenAiCompatMessage::Simple {
            role: "system",
            content: crate::context::wire_history::OpenAiCompatContent::Text(Cow::Borrowed(
                system_prompt,
            )),
        });
    }
    messages.extend(build_openai_compat_messages(
        &prep,
        data_dir,
        options.replay_ctx,
        openrouter,
        options.reads,
        keep_wire_tools,
    ));
    append_openai_compat_transient_images(&mut messages, options.transient_images_b64);
    if let Some(prefill) = trimmed_reply_prefill(options.reply_prefill.as_deref()) {
        messages.push(OpenAiCompatMessage::Simple {
            role: "assistant",
            content: crate::context::wire_history::OpenAiCompatContent::Text(Cow::Borrowed(
                prefill,
            )),
        });
    }
    let chat_out = crate::media_wire::chat_output_fields(options.media_out, true, options.voice);
    let (modalities, audio) = match chat_out {
        Some(out) => (Some(out.modalities), out.audio),
        None => (None, None),
    };
    let extra_has_reasoning = options
        .extra_body_fields
        .as_ref()
        .is_some_and(|m| m.contains_key("reasoning"));
    let image_config = (openrouter && options.media_out.contains(Modality::Image))
        .then(|| options.media_pick.image_wire_fields(PickWire::ChatImage))
        .flatten();
    let omit_stream_options = has_cap(options, CachedCapability::NoStreamOptions);
    let use_max_completion = has_cap(options, CachedCapability::UseMaxCompletionTokens);
    let omit_sampling = has_cap(options, CachedCapability::NoSamplingWithThinking);
    let omit_reasoning = has_cap(options, CachedCapability::NoReasoning);
    let body = OpenAiCompatChatBody {
        tools: options.tools_wire.filter(|t| !t.is_empty()),
        model,
        messages,
        stream: true,
        store: options.private_requests.then_some(false),
        stream_options: (!omit_stream_options).then_some(StreamOptionsWire {
            include_usage: true,
        }),
        provider: openrouter.then(|| OpenRouterProviderPref {
            data_collection: "deny",
            zdr: (options.private_requests || !options.store).then_some(true),
        }),
        cache_control: (openrouter && !options.disable_prompt_cache)
            .then_some(CacheControlEphemeral { kind: "ephemeral" }),
        session_id: (openrouter && !options.disable_prompt_cache && !options.private_requests)
            .then(|| {
                options
                    .replay_ctx
                    .map(crate::replay_policy::ReplayContext::openai_prompt_cache_key)
            })
            .flatten(),
        modalities,
        audio,
        reasoning_effort: (!extra_has_reasoning && !omit_reasoning)
            .then(|| openai_effort(&gen_params.reasoning_effort))
            .flatten(),
        temperature: (!omit_sampling)
            .then_some(gen_params.temperature_milli.map(MilliNumber))
            .flatten(),
        max_tokens: (!use_max_completion)
            .then_some(gen_params.max_output_tokens)
            .flatten(),
        max_completion_tokens: use_max_completion
            .then_some(gen_params.max_output_tokens)
            .flatten(),
        top_p: (!omit_sampling)
            .then_some(gen_params.top_p_milli.map(MilliNumber))
            .flatten(),
        image_config,
    };
    encode_typed_body(&body, needs_dom_finalization(options))
}
