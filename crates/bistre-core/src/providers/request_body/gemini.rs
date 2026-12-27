//! Google Gemini Interactions and `generateContent` request body builders.

use std::collections::HashMap;
use std::path::Path;

use bistre_protocol::{GenerationParams, NodeRecord, ProviderDialect, ReasoningEffort};
use serde_json::Value;

use super::{chain_skip, insert_sampling_params, provider_tools, put, service_tier_wire};
use crate::media_wire::PickWire;
use crate::providers::StreamRequestOptions;
use crate::registry::Modality;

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
        ReasoningEffort::Adaptive if model_supports_reasoning == Some(false) => {
            GeminiThinking::Omit
        }
        ReasoningEffort::Adaptive => GeminiThinking::Dynamic,
        other => other.budget_tokens().map_or_else(
            || GeminiThinking::Level(other.as_str()),
            GeminiThinking::Budget,
        ),
    }
}

pub(super) fn gemini_generate_content_url(base: &str, model: &str) -> String {
    let clean = model.strip_prefix("models/").unwrap_or(model);
    format!("{base}/v1beta/models/{clean}:streamGenerateContent?alt=sse")
}

fn build_gemini_interactions_gen_config(
    gen_params: &GenerationParams,
    model_supports_reasoning: Option<bool>,
) -> serde_json::Map<String, Value> {
    let mut gen_cfg = serde_json::Map::new();
    insert_sampling_params(&mut gen_cfg, gen_params, Some("max_output_tokens"), "top_p");
    match gemini_thinking(&gen_params.reasoning_effort, model_supports_reasoning) {
        GeminiThinking::Omit => {}
        mode => {
            if let GeminiThinking::Level(level) = mode {
                put(&mut gen_cfg, "thinking_level", level);
            } else if let GeminiThinking::Budget(budget) = mode {
                put(&mut gen_cfg, "thinking_budget", budget);
            }
            put(&mut gen_cfg, "thinking_summaries", "auto");
        }
    }
    gen_cfg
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
        chain_skip(store, options),
        keep_wire_tools,
        options,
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
            put(&mut obj, "tools", all);
        }
    }
    put(
        &mut obj,
        "model",
        model.strip_prefix("models/").unwrap_or(model),
    );
    let chained = store && options.previous_server_id.is_some();
    if !system_prompt.trim().is_empty() && !chained {
        put(&mut obj, "system_instruction", system_prompt);
    }
    put(&mut obj, "input", turns);
    put(&mut obj, "stream", true);
    put(&mut obj, "store", store);
    if store && let Some(prev_id) = options.previous_server_id {
        put(&mut obj, "previous_interaction_id", prev_id);
    }
    if store && options.background_long_decode {
        put(&mut obj, "background", true);
    }
    if let Some(tier_str) = service_tier_wire(options.service_tier, "standard") {
        put(&mut obj, "service_tier", tier_str);
    }
    let gen_cfg =
        build_gemini_interactions_gen_config(gen_params, options.model_supports_reasoning);
    if !gen_cfg.is_empty() {
        put(&mut obj, "generation_config", Value::Object(gen_cfg));
    }
    if options.media_out.contains(Modality::Image)
        && let Some(fields) = options.media_pick.image_wire_fields(PickWire::GeminiImage)
        && let Ok(val) = serde_json::to_value(fields)
    {
        put(&mut obj, "response_format", val);
    }
    Value::Object(obj)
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
    crate::providers::privacy_policy::apply_gemini_gc_prefix(
        &mut obj,
        system_prompt,
        base_tools,
        has_tools,
        options,
    );
    put(&mut obj, "contents", contents);
    let mut gen_cfg = serde_json::Map::new();
    insert_sampling_params(&mut gen_cfg, gen_params, Some("maxOutputTokens"), "topP");
    match gemini_thinking(
        &gen_params.reasoning_effort,
        options.model_supports_reasoning,
    ) {
        GeminiThinking::Omit => {}
        mode => {
            let mut tc = serde_json::Map::new();
            put(&mut tc, "includeThoughts", true);
            if let GeminiThinking::Level(level) = mode {
                put(&mut tc, "thinkingLevel", level.to_ascii_uppercase());
            } else if let GeminiThinking::Budget(budget) = mode {
                put(&mut tc, "thinkingBudget", budget);
            }
            put(&mut gen_cfg, "thinkingConfig", Value::Object(tc));
        }
    }
    if let Some(tier_str) = service_tier_wire(options.service_tier, "standard") {
        put(&mut obj, "serviceTier", tier_str);
    }
    if options.media_out.contains(Modality::Image)
        && let Some(fields) = options
            .media_pick
            .image_wire_fields(PickWire::GeminiContentImage)
        && let Ok(val) = serde_json::to_value(fields)
    {
        put(&mut gen_cfg, "imageConfig", val);
    }
    if !gen_cfg.is_empty() {
        put(&mut obj, "generationConfig", Value::Object(gen_cfg));
    }
    Value::Object(obj)
}
