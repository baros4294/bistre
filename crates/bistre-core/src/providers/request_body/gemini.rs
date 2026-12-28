//! Google Gemini Interactions and `generateContent` typed request body builders.

use std::collections::HashMap;
use std::path::Path;

use bistre_protocol::{GenerationParams, NodeRecord, ProviderDialect, ReasoningEffort};
use serde::Serialize;

use super::{
    MilliNumber, chain_skip, encode_typed_body, has_cap, needs_dom_finalization, service_tier_wire,
};
use crate::agent_tools::WireTool;
use crate::capability_cache::CachedCapability;
use crate::context::parsed_history::WireHistoryPrep;
use crate::context::wire_history_gemini::{
    GeminiContent, GeminiGcTool, GeminiInteractionStep, GeminiInteractionTurn,
    append_gemini_gc_transient_images, append_gemini_interactions_transient_images,
    build_gemini_generate_contents, build_gemini_interactions_input, gemini_generate_content_tools,
    steps_to_turns,
};
use crate::media_wire::PickWire;
use crate::paid_tools::{PaidToolWire, is_replaced_by_paid_search, paid_tool_wires};
use crate::privacy_policy::WireBody;
use crate::providers::StreamRequestOptions;
use crate::registry::Modality;
use crate::tool_call_ids::MAX_TOOL_CALL_ID_LEN;

/// Gemini thinking configuration: either a dynamic summary request, a level string, or an
/// integer token budget.
enum GeminiThinking<'a> {
    Omit,
    Dynamic,
    Level(&'a str),
    Budget(u32),
}

fn gemini_level_to_budget(level: &str) -> u32 {
    match level.to_ascii_lowercase().as_str() {
        "minimal" | "low" => 1_024,
        "medium" => 8_192,
        _ => 24_576,
    }
}

fn gemini_thinking<'a>(
    effort: &'a ReasoningEffort,
    options: &StreamRequestOptions<'_>,
) -> GeminiThinking<'a> {
    if has_cap(options, CachedCapability::NoReasoning) {
        return GeminiThinking::Omit;
    }
    let resolved = match effort {
        ReasoningEffort::Off => GeminiThinking::Omit,
        ReasoningEffort::Adaptive if options.model_supports_reasoning == Some(false) => {
            GeminiThinking::Omit
        }
        ReasoningEffort::Adaptive => GeminiThinking::Dynamic,
        other => other.budget_tokens().map_or_else(
            || GeminiThinking::Level(other.as_str()),
            GeminiThinking::Budget,
        ),
    };
    match resolved {
        GeminiThinking::Level(level)
            if has_cap(options, CachedCapability::GeminiThinkingBudget) =>
        {
            GeminiThinking::Budget(gemini_level_to_budget(level))
        }
        other => other,
    }
}

pub(super) fn gemini_generate_content_url(base: &str, model: &str) -> String {
    let clean = model.strip_prefix("models/").unwrap_or(model);
    format!("{base}/v1beta/models/{clean}:streamGenerateContent?alt=sse")
}

#[derive(Serialize)]
#[serde(untagged)]
enum GeminiInteractionsTool<'a> {
    Paid(PaidToolWire),
    Builtin {
        #[serde(rename = "type")]
        kind: &'static str,
    },
    Borrowed(&'a WireTool),
}

#[derive(Serialize)]
struct GeminiInteractionsGenConfig<'a> {
    #[serde(skip_serializing_if = "Option::is_none")]
    temperature: Option<MilliNumber>,
    #[serde(skip_serializing_if = "Option::is_none")]
    max_output_tokens: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    top_p: Option<MilliNumber>,
    #[serde(skip_serializing_if = "Option::is_none")]
    thinking_level: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    thinking_budget: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    thinking_summaries: Option<&'static str>,
}

impl<'a> GeminiInteractionsGenConfig<'a> {
    fn build(gen_params: &'a GenerationParams, options: &StreamRequestOptions<'_>) -> Option<Self> {
        let (thinking_level, thinking_budget, thinking_summaries) =
            match gemini_thinking(&gen_params.reasoning_effort, options) {
                GeminiThinking::Omit => (None, None, None),
                GeminiThinking::Dynamic => (None, None, Some("auto")),
                GeminiThinking::Level(level) => (Some(level), None, Some("auto")),
                GeminiThinking::Budget(budget) => (None, Some(budget), Some("auto")),
            };
        let omit_sampling = has_cap(options, CachedCapability::NoSamplingWithThinking);
        let cfg = Self {
            temperature: (!omit_sampling)
                .then_some(gen_params.temperature_milli.map(MilliNumber))
                .flatten(),
            max_output_tokens: gen_params.max_output_tokens,
            top_p: (!omit_sampling)
                .then_some(gen_params.top_p_milli.map(MilliNumber))
                .flatten(),
            thinking_level,
            thinking_budget,
            thinking_summaries,
        };
        let has_any = cfg.temperature.is_some()
            || cfg.max_output_tokens.is_some()
            || cfg.top_p.is_some()
            || cfg.thinking_summaries.is_some();
        has_any.then_some(cfg)
    }
}

#[derive(Serialize)]
#[serde(untagged)]
enum GeminiInteractionsInput<'a> {
    Steps(Vec<GeminiInteractionStep<'a>>),
    Turns(Vec<GeminiInteractionTurn<'a>>),
}

#[derive(Serialize)]
struct GeminiInteractionsBody<'a> {
    #[serde(skip_serializing_if = "Option::is_none")]
    tools: Option<Vec<GeminiInteractionsTool<'a>>>,
    model: &'a str,
    #[serde(skip_serializing_if = "Option::is_none")]
    system_instruction: Option<&'a str>,
    input: GeminiInteractionsInput<'a>,
    stream: bool,
    store: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    previous_interaction_id: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    background: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    service_tier: Option<&'static str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    generation_config: Option<GeminiInteractionsGenConfig<'a>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    response_format: Option<crate::media_pick::ImageWireFields<'a>>,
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
) -> WireBody {
    let base_tools = options.tools_wire.unwrap_or(&[]);
    let has_tools = !base_tools.is_empty() || options.provider_tools || options.paid_tools.any();
    let keep_wire_tools =
        !options.flatten_tool_history || has_tools || options.previous_server_id.is_some();
    let prep = WireHistoryPrep::new(
        history,
        chain_skip(store, options),
        options.replay_ctx,
        MAX_TOOL_CALL_ID_LEN,
    );
    let mut turns =
        build_gemini_interactions_input(&prep, data_dir, gemini_uris, keep_wire_tools, options);
    append_gemini_interactions_transient_images(&mut turns, options.transient_images_b64);
    let tools = has_tools
        .then(|| {
            let mut all = Vec::with_capacity(base_tools.len().saturating_add(4));
            for paid in paid_tool_wires(ProviderDialect::GoogleGemini, options.paid_tools)
                .into_iter()
                .flatten()
            {
                all.push(GeminiInteractionsTool::Paid(paid));
            }
            for tool in base_tools {
                if !is_replaced_by_paid_search(options.paid_tools, tool) {
                    all.push(GeminiInteractionsTool::Borrowed(tool));
                }
            }
            if options.provider_tools {
                all.push(GeminiInteractionsTool::Builtin {
                    kind: "url_context",
                });
                all.push(GeminiInteractionsTool::Builtin {
                    kind: "code_execution",
                });
            }
            all
        })
        .filter(|t| !t.is_empty());
    let chained = store && options.previous_server_id.is_some();
    let effective_store = store && !options.private_requests;
    let input = if has_cap(options, CachedCapability::GeminiTurnList) {
        GeminiInteractionsInput::Turns(steps_to_turns(turns))
    } else {
        GeminiInteractionsInput::Steps(turns)
    };
    let omit_service_tier = has_cap(options, CachedCapability::NoServiceTier);
    let body = GeminiInteractionsBody {
        tools,
        model: model.strip_prefix("models/").unwrap_or(model),
        system_instruction: (!system_prompt.trim().is_empty() && !chained).then_some(system_prompt),
        input,
        stream: true,
        store: effective_store,
        previous_interaction_id: effective_store
            .then_some(options.previous_server_id)
            .flatten(),
        background: (effective_store && options.background_long_decode).then_some(true),
        service_tier: (!omit_service_tier)
            .then(|| service_tier_wire(options.service_tier, "standard"))
            .flatten(),
        generation_config: GeminiInteractionsGenConfig::build(gen_params, options),
        response_format: options
            .media_out
            .contains(Modality::Image)
            .then(|| options.media_pick.image_wire_fields(PickWire::GeminiImage))
            .flatten(),
    };
    encode_typed_body(&body, needs_dom_finalization(options))
}

#[derive(Serialize)]
struct GeminiSystemPart<'a> {
    text: &'a str,
}

#[derive(Serialize)]
struct GeminiSystemInstruction<'a> {
    parts: [GeminiSystemPart<'a>; 1],
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct GeminiGcThinkingConfig {
    include_thoughts: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    thinking_level: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    thinking_budget: Option<u32>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct GeminiGcGenConfig<'a> {
    #[serde(skip_serializing_if = "Option::is_none")]
    temperature: Option<MilliNumber>,
    #[serde(skip_serializing_if = "Option::is_none")]
    max_output_tokens: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    top_p: Option<MilliNumber>,
    #[serde(skip_serializing_if = "Option::is_none")]
    thinking_config: Option<GeminiGcThinkingConfig>,
    #[serde(skip_serializing_if = "Option::is_none")]
    image_config: Option<crate::media_pick::ImageWireFields<'a>>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct GeminiGenerateContentBody<'a> {
    #[serde(skip_serializing_if = "Option::is_none")]
    cached_content: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    tools: Option<Vec<GeminiGcTool<'a>>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    system_instruction: Option<GeminiSystemInstruction<'a>>,
    contents: Vec<GeminiContent<'a>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    service_tier: Option<&'static str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    generation_config: Option<GeminiGcGenConfig<'a>>,
}

pub(crate) fn gemini_generate_content_body<S: std::hash::BuildHasher>(
    system_prompt: &str,
    history: &[NodeRecord],
    gen_params: &GenerationParams,
    data_dir: Option<&Path>,
    gemini_uris: &HashMap<String, String, S>,
    options: &StreamRequestOptions<'_>,
) -> WireBody {
    let base_tools = options.tools_wire.unwrap_or(&[]);
    let has_tools = !base_tools.is_empty() || options.provider_tools || options.paid_tools.any();
    let keep_wire_tools = !options.flatten_tool_history || has_tools;
    let prep = WireHistoryPrep::new(history, 0, options.replay_ctx, MAX_TOOL_CALL_ID_LEN);
    let mut contents = build_gemini_generate_contents(
        &prep,
        data_dir,
        gemini_uris,
        options.replay_ctx,
        options.reads,
        keep_wire_tools,
    );
    append_gemini_gc_transient_images(&mut contents, options.transient_images_b64);
    let cached_content = (!options.disable_prompt_cache)
        .then(|| {
            options
                .gemini_cached_content
                .map(str::trim)
                .filter(|s| !s.is_empty())
        })
        .flatten();
    let (tools, system_instruction) = if cached_content.is_some() {
        (None, None)
    } else {
        let tools = has_tools
            .then(|| {
                gemini_generate_content_tools(
                    base_tools,
                    options.paid_tools.search,
                    options.provider_tools,
                )
            })
            .filter(|t| !t.is_empty());
        let sys = (!system_prompt.trim().is_empty()).then_some(GeminiSystemInstruction {
            parts: [GeminiSystemPart {
                text: system_prompt,
            }],
        });
        (tools, sys)
    };
    let thinking_config = match gemini_thinking(&gen_params.reasoning_effort, options) {
        GeminiThinking::Omit => None,
        GeminiThinking::Dynamic => Some(GeminiGcThinkingConfig {
            include_thoughts: true,
            thinking_level: None,
            thinking_budget: None,
        }),
        GeminiThinking::Level(level) => Some(GeminiGcThinkingConfig {
            include_thoughts: true,
            thinking_level: Some(level.to_ascii_uppercase()),
            thinking_budget: None,
        }),
        GeminiThinking::Budget(budget) => Some(GeminiGcThinkingConfig {
            include_thoughts: true,
            thinking_level: None,
            thinking_budget: Some(budget),
        }),
    };
    let image_config = options
        .media_out
        .contains(Modality::Image)
        .then(|| {
            options
                .media_pick
                .image_wire_fields(PickWire::GeminiContentImage)
        })
        .flatten();
    let omit_sampling = has_cap(options, CachedCapability::NoSamplingWithThinking);
    let gen_cfg = GeminiGcGenConfig {
        temperature: (!omit_sampling)
            .then_some(gen_params.temperature_milli.map(MilliNumber))
            .flatten(),
        max_output_tokens: gen_params.max_output_tokens,
        top_p: (!omit_sampling)
            .then_some(gen_params.top_p_milli.map(MilliNumber))
            .flatten(),
        thinking_config,
        image_config,
    };
    let has_gen_cfg = gen_cfg.temperature.is_some()
        || gen_cfg.max_output_tokens.is_some()
        || gen_cfg.top_p.is_some()
        || gen_cfg.thinking_config.is_some()
        || gen_cfg.image_config.is_some();
    let omit_service_tier = has_cap(options, CachedCapability::NoServiceTier);
    let body = GeminiGenerateContentBody {
        cached_content,
        tools,
        system_instruction,
        contents,
        service_tier: (!omit_service_tier)
            .then(|| service_tier_wire(options.service_tier, "standard"))
            .flatten(),
        generation_config: has_gen_cfg.then_some(gen_cfg),
    };
    encode_typed_body(&body, needs_dom_finalization(options))
}
