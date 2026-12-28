//! Anthropic Messages API typed request body builder, token budget resolution, and tool wiring.

use std::borrow::Cow;
use std::collections::HashMap;
use std::path::Path;

use bistre_protocol::{GenerationParams, NodeRecord, ReasoningEffort};
use serde::Serialize;
use serde::ser::SerializeMap as _;

use super::{
    MilliNumber, encode_typed_body, has_cap, needs_dom_finalization, trimmed_reply_prefill,
};
use crate::agent_tools::WireTool;
use crate::capability_cache::CachedCapability;
use crate::context::parsed_history::WireHistoryPrep;
use crate::context::wire_history::{
    AnthropicCacheControl, AnthropicContent, AnthropicMessage, append_anthropic_transient_images,
    build_anthropic_messages,
};
use crate::paid_tools::is_replaced_by_paid_search;
use crate::privacy_policy::WireBody;
use crate::providers::StreamRequestOptions;
use crate::tool_call_ids::MAX_TOOL_CALL_ID_LEN;

/// Anthropic's verified production link reader and code runner tool versions.
pub(crate) const ANTHROPIC_WEB_FETCH: &str = "web_fetch_20250910";
pub(crate) const ANTHROPIC_CODE_EXECUTION: &str = "code_execution_20250825";
const ANTHROPIC_WEB_SEARCH: &str = "web_search_20260209";

/// Most links Anthropic's `web_fetch` reads in one request, and the most tokens each one
/// adds.
pub(super) const MAX_PROVIDER_FETCHES: u32 = 5;
const MAX_PROVIDER_FETCH_TOKENS: u32 = 20_000;
const MAX_PROVIDER_SEARCHES: u32 = 5;

fn cache_control_wire(cache_1h: bool) -> AnthropicCacheControl {
    AnthropicCacheControl {
        kind: "ephemeral",
        ttl: cache_1h.then_some("1h"),
    }
}

/// Resolves Anthropic `max_tokens` and optional manual `thinking.budget_tokens` safely:
/// - Defaults thinking `max_tokens` to `model_max_output.unwrap_or(32_000).min(64_000)`.
/// - Never clamps `max_tokens` upward past `model_max_output`.
/// - Guarantees `budget_tokens < max_tokens` whenever a manual thinking budget is active.
#[must_use]
pub(crate) fn resolve_anthropic_token_budget(
    gen_params: &GenerationParams,
    thinking_active: bool,
    model_max_output: Option<u32>,
) -> (u32, Option<u32>) {
    let model_cap = model_max_output.filter(|&m| m > 0);
    let default_max_tokens = if thinking_active {
        model_cap.unwrap_or(32_000).min(64_000)
    } else {
        model_cap.map_or(4_096, |cap| cap.min(4_096))
    };
    let mut max_tokens = gen_params.max_output_tokens.unwrap_or(default_max_tokens);
    let mut effective_budget = gen_params.reasoning_effort.budget_tokens();
    if let Some(budget) = effective_budget {
        let desired = max_tokens.max(budget.saturating_add(1_024));
        max_tokens = model_cap.map_or(desired, |cap| desired.min(cap));
        if budget >= max_tokens {
            let clamped = max_tokens.saturating_sub(1);
            effective_budget = (clamped > 0).then_some(clamped);
        }
    } else if let Some(cap) = model_cap {
        max_tokens = max_tokens.min(cap);
    }
    (max_tokens, effective_budget)
}

/// Streams a borrowed typed [`WireTool`] with an optional trailing `"cache_control"` field.
struct AnthropicBaseTool<'a> {
    tool: &'a WireTool,
    cache_control: Option<AnthropicCacheControl>,
}

impl Serialize for AnthropicBaseTool<'_> {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let Some(cc) = &self.cache_control else {
            return self.tool.serialize(serializer);
        };
        match self.tool {
            WireTool::AnthropicFunction { def, defer_loading } => {
                let len = if *defer_loading { 5 } else { 4 };
                let mut map = serializer.serialize_map(Some(len))?;
                if *defer_loading {
                    map.serialize_entry("defer_loading", &true)?;
                }
                map.serialize_entry("description", &*def.description)?;
                map.serialize_entry("input_schema", &def.parameters)?;
                map.serialize_entry("name", &*def.name)?;
                map.serialize_entry("cache_control", cc)?;
                map.end()
            }
            WireTool::AnthropicToolSearch { kind, name } => {
                let mut map = serializer.serialize_map(Some(3))?;
                map.serialize_entry("name", name)?;
                map.serialize_entry("type", kind)?;
                map.serialize_entry("cache_control", cc)?;
                map.end()
            }
            other => other.serialize(serializer),
        }
    }
}

#[derive(Serialize)]
#[serde(untagged)]
enum AnthropicToolEntry<'a> {
    WebFetch {
        #[serde(rename = "type")]
        kind: &'static str,
        name: &'static str,
        max_uses: u32,
        max_content_tokens: u32,
        #[serde(skip_serializing_if = "Option::is_none")]
        cache_control: Option<AnthropicCacheControl>,
    },
    CodeExecution {
        #[serde(rename = "type")]
        kind: &'static str,
        name: &'static str,
        #[serde(skip_serializing_if = "Option::is_none")]
        cache_control: Option<AnthropicCacheControl>,
    },
    PaidWebSearch {
        #[serde(rename = "type")]
        kind: &'static str,
        name: &'static str,
        max_uses: u32,
        #[serde(skip_serializing_if = "Option::is_none")]
        cache_control: Option<AnthropicCacheControl>,
    },
    Base(AnthropicBaseTool<'a>),
}

impl AnthropicToolEntry<'_> {
    const fn is_deferred(&self) -> bool {
        match self {
            Self::Base(base) => base.tool.is_deferred(),
            _ => false,
        }
    }

    const fn set_cache_control(&mut self, cc: AnthropicCacheControl) {
        match self {
            Self::WebFetch { cache_control, .. }
            | Self::CodeExecution { cache_control, .. }
            | Self::PaidWebSearch { cache_control, .. } => *cache_control = Some(cc),
            Self::Base(base) => base.cache_control = Some(cc),
        }
    }
}

fn build_anthropic_tools<'a>(
    base_tools: &'a [WireTool],
    options: &StreamRequestOptions<'_>,
    cc: AnthropicCacheControl,
) -> Option<Vec<AnthropicToolEntry<'a>>> {
    let mut t_arr = Vec::with_capacity(base_tools.len().saturating_add(3));
    if options.provider_tools {
        t_arr.push(AnthropicToolEntry::WebFetch {
            kind: ANTHROPIC_WEB_FETCH,
            name: "web_fetch",
            max_uses: MAX_PROVIDER_FETCHES,
            max_content_tokens: MAX_PROVIDER_FETCH_TOKENS,
            cache_control: None,
        });
        t_arr.push(AnthropicToolEntry::CodeExecution {
            kind: ANTHROPIC_CODE_EXECUTION,
            name: "code_execution",
            cache_control: None,
        });
    }
    if options.paid_tools.search {
        t_arr.push(AnthropicToolEntry::PaidWebSearch {
            kind: ANTHROPIC_WEB_SEARCH,
            name: "web_search",
            max_uses: MAX_PROVIDER_SEARCHES,
            cache_control: None,
        });
    }
    for tool in base_tools {
        if options.provider_tools && tool.name() == "web_fetch" {
            continue;
        }
        if is_replaced_by_paid_search(options.paid_tools, tool) {
            continue;
        }
        t_arr.push(AnthropicToolEntry::Base(AnthropicBaseTool {
            tool,
            cache_control: None,
        }));
    }
    if t_arr.is_empty() {
        return None;
    }
    // Place `cache_control` strictly on the last non-deferred tool so deferred MCP
    // schemas never break the cached prefix (`4B-3`).
    if !options.disable_prompt_cache
        && let Some(last_non_deferred) = t_arr.iter_mut().rev().find(|t| !t.is_deferred())
    {
        last_non_deferred.set_cache_control(cc);
    }
    Some(t_arr)
}

#[derive(Serialize)]
struct AnthropicSystemBlock<'a> {
    #[serde(rename = "type")]
    kind: &'static str,
    text: &'a str,
    #[serde(skip_serializing_if = "Option::is_none")]
    cache_control: Option<AnthropicCacheControl>,
}

#[derive(Serialize)]
struct AnthropicContextEdit {
    #[serde(rename = "type")]
    kind: &'static str,
    exclude_tools: [&'static str; 1],
}

#[derive(Serialize)]
struct AnthropicContextManagement {
    edits: [AnthropicContextEdit; 1],
}

#[derive(Serialize)]
#[serde(tag = "type")]
enum AnthropicThinking {
    #[serde(rename = "adaptive")]
    Adaptive {
        #[serde(skip_serializing_if = "Option::is_none")]
        display: Option<&'static str>,
    },
    #[serde(rename = "enabled")]
    Enabled { budget_tokens: u32 },
}

#[derive(Serialize)]
struct AnthropicOutputConfig<'a> {
    effort: &'a str,
}

fn resolve_anthropic_thinking<'a>(
    effort: &'a ReasoningEffort,
    effective_budget: Option<u32>,
    max_tokens: u32,
    options: &StreamRequestOptions<'_>,
) -> (Option<AnthropicThinking>, Option<AnthropicOutputConfig<'a>>) {
    if has_cap(options, CachedCapability::NoReasoning) {
        return (None, None);
    }
    let display =
        (!has_cap(options, CachedCapability::NoAnthropicThinkingDisplay)).then_some("summarized");
    let (thinking, output_config) = match effort {
        ReasoningEffort::Off => (None, None),
        ReasoningEffort::Adaptive if options.model_supports_reasoning == Some(false) => {
            (None, None)
        }
        ReasoningEffort::Adaptive => (Some(AnthropicThinking::Adaptive { display }), None),
        e if e.budget_tokens().is_some() => (
            effective_budget.map(|budget_tokens| AnthropicThinking::Enabled { budget_tokens }),
            None,
        ),
        e => (
            Some(AnthropicThinking::Adaptive { display }),
            Some(AnthropicOutputConfig { effort: e.as_str() }),
        ),
    };
    if has_cap(options, CachedCapability::NoAnthropicAdaptiveThinking)
        && matches!(thinking, Some(AnthropicThinking::Adaptive { .. }))
    {
        let budget = 8_192_u32.min(max_tokens.saturating_sub(1));
        if budget == 0 {
            return (None, None);
        }
        return (
            Some(AnthropicThinking::Enabled {
                budget_tokens: budget,
            }),
            output_config,
        );
    }
    (thinking, output_config)
}

#[derive(Serialize)]
struct AnthropicMessagesBody<'a> {
    #[serde(skip_serializing_if = "Option::is_none")]
    tools: Option<Vec<AnthropicToolEntry<'a>>>,
    model: &'a str,
    max_tokens: u32,
    #[serde(skip_serializing_if = "Option::is_none")]
    cache_control: Option<AnthropicCacheControl>,
    #[serde(skip_serializing_if = "Option::is_none")]
    system: Option<[AnthropicSystemBlock<'a>; 1]>,
    messages: Vec<AnthropicMessage<'a>>,
    stream: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    context_management: Option<AnthropicContextManagement>,
    #[serde(skip_serializing_if = "Option::is_none")]
    thinking: Option<AnthropicThinking>,
    #[serde(skip_serializing_if = "Option::is_none")]
    output_config: Option<AnthropicOutputConfig<'a>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    temperature: Option<MilliNumber>,
    #[serde(skip_serializing_if = "Option::is_none")]
    top_p: Option<MilliNumber>,
    #[serde(skip_serializing_if = "Option::is_none")]
    service_tier: Option<&'static str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    speed: Option<&'static str>,
}

pub(crate) fn anthropic_messages_body<S: std::hash::BuildHasher>(
    model: &str,
    system_prompt: &str,
    history: &[NodeRecord],
    gen_params: &GenerationParams,
    data_dir: Option<&Path>,
    remote_refs: &HashMap<String, String, S>,
    options: &StreamRequestOptions<'_>,
) -> WireBody {
    let base_tools = options.tools_wire.unwrap_or(&[]);
    let has_tools = !base_tools.is_empty() || options.provider_tools || options.paid_tools.any();
    let keep_wire_tools = !options.flatten_tool_history || has_tools;
    let prep = WireHistoryPrep::new(history, 0, options.replay_ctx, MAX_TOOL_CALL_ID_LEN);
    let mut messages = build_anthropic_messages(
        &prep,
        data_dir,
        remote_refs,
        options.replay_ctx,
        options.reads,
        keep_wire_tools,
    );
    append_anthropic_transient_images(&mut messages, options.transient_images_b64);
    if let Some(prefill) = trimmed_reply_prefill(options.reply_prefill.as_deref()) {
        messages.push(AnthropicMessage {
            role: "assistant",
            content: AnthropicContent::Text(Cow::Borrowed(prefill)),
        });
    }
    let no_reasoning = has_cap(options, CachedCapability::NoReasoning);
    let thinking_active = if no_reasoning {
        false
    } else {
        match &gen_params.reasoning_effort {
            ReasoningEffort::Off => false,
            ReasoningEffort::Adaptive => options.model_supports_reasoning != Some(false),
            _ => true,
        }
    };
    let (max_tokens, effective_budget) = if no_reasoning {
        let cap = options.model_max_output.filter(|&m| m > 0);
        let default_max = cap.map_or(4_096, |c| c.min(4_096));
        let raw = gen_params.max_output_tokens.unwrap_or(default_max);
        (cap.map_or(raw, |c| raw.min(c)), None)
    } else {
        resolve_anthropic_token_budget(gen_params, thinking_active, options.model_max_output)
    };
    let cc = cache_control_wire(options.anthropic_cache_1h);
    let downgrade_top_cache = !options.disable_prompt_cache
        && has_cap(options, CachedCapability::NoAnthropicTopLevelCache);
    if downgrade_top_cache && let Some(last_msg) = messages.last_mut() {
        last_msg.apply_trailing_cache_control(cc);
    }
    let (thinking, output_config) = resolve_anthropic_thinking(
        &gen_params.reasoning_effort,
        effective_budget,
        max_tokens,
        options,
    );
    let omit_sampling =
        thinking.is_some() || has_cap(options, CachedCapability::NoSamplingWithThinking);
    let (service_tier, speed) = if has_cap(options, CachedCapability::NoServiceTier) {
        (None, None)
    } else {
        match options.service_tier {
            bistre_protocol::ServiceTier::Auto | bistre_protocol::ServiceTier::Flex => (None, None),
            bistre_protocol::ServiceTier::Standard => (Some("standard_only"), None),
            bistre_protocol::ServiceTier::Priority | bistre_protocol::ServiceTier::Fast => {
                (Some("auto"), Some("fast"))
            }
        }
    };
    let body = AnthropicMessagesBody {
        tools: has_tools
            .then(|| build_anthropic_tools(base_tools, options, cc))
            .flatten(),
        model,
        max_tokens,
        cache_control: (!options.disable_prompt_cache && !downgrade_top_cache).then_some(cc),
        system: (!system_prompt.trim().is_empty()).then(|| {
            [AnthropicSystemBlock {
                kind: "text",
                text: system_prompt,
                cache_control: (!options.disable_prompt_cache).then_some(cc),
            }]
        }),
        messages,
        stream: true,
        context_management: options.anthropic_server_compaction.then_some(
            AnthropicContextManagement {
                edits: [AnthropicContextEdit {
                    kind: "clear_tool_uses_20250919",
                    exclude_tools: ["tool_search"],
                }],
            },
        ),
        thinking,
        output_config,
        temperature: (!omit_sampling)
            .then_some(gen_params.temperature_milli.map(MilliNumber))
            .flatten(),
        top_p: (!omit_sampling)
            .then_some(gen_params.top_p_milli.map(MilliNumber))
            .flatten(),
        service_tier,
        speed,
    };
    encode_typed_body(&body, needs_dom_finalization(options))
}
