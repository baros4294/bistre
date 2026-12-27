//! Anthropic Messages API request body builder, token budget resolution, and tool wiring.

use std::collections::HashMap;
use std::path::Path;

use bistre_protocol::{GenerationParams, NodeRecord, ProviderDialect, ReasoningEffort};
use serde_json::{Value, json};

use super::{append_reply_prefill, insert_sampling_params, put};
use crate::providers::StreamRequestOptions;

/// Anthropic's verified production link reader and code runner tool versions.
pub(crate) const ANTHROPIC_WEB_FETCH: &str = "web_fetch_20250910";
pub(crate) const ANTHROPIC_CODE_EXECUTION: &str = "code_execution_20250825";

/// Most links Anthropic's `web_fetch` reads in one request, and the most tokens each one
/// adds.
pub(super) const MAX_PROVIDER_FETCHES: u32 = 5;
const MAX_PROVIDER_FETCH_TOKENS: u32 = 20_000;

pub(super) fn anthropic_provider_tools() -> Vec<Value> {
    vec![
        json!({
            "type": ANTHROPIC_WEB_FETCH,
            "name": "web_fetch",
            "max_uses": MAX_PROVIDER_FETCHES,
            "max_content_tokens": MAX_PROVIDER_FETCH_TOKENS,
        }),
        json!({ "type": ANTHROPIC_CODE_EXECUTION, "name": "code_execution" }),
    ]
}

pub(crate) fn anthropic_cache_control(cache_1h: bool) -> Value {
    if cache_1h {
        json!({ "type": "ephemeral", "ttl": "1h" })
    } else {
        json!({ "type": "ephemeral" })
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

fn build_anthropic_tools(
    base_tools: &[Value],
    options: &StreamRequestOptions<'_>,
    cc: &Value,
) -> Option<Vec<Value>> {
    // The provider's `web_fetch` takes the name of Bistre's, which a request may hold
    // once; its tools go first so the cache mark stays on the last of Bistre's.
    let mut t_arr = if options.provider_tools {
        anthropic_provider_tools()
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
    if t_arr.is_empty() {
        return None;
    }
    // Place `cache_control` strictly on the last non-deferred tool so deferred MCP
    // schemas never break the cached prefix (`4B-3`).
    if !options.disable_prompt_cache
        && let Some(last_non_deferred) = t_arr
            .iter_mut()
            .rev()
            .find(|t| t.get("defer_loading").and_then(Value::as_bool) != Some(true))
            .and_then(Value::as_object_mut)
    {
        last_non_deferred.insert("cache_control".to_owned(), cc.clone());
    }
    Some(t_arr)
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
    let base_tools = options.tools_wire.unwrap_or(&[]);
    let has_tools = !base_tools.is_empty() || options.provider_tools || options.paid_tools.any();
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
    append_reply_prefill(&mut messages, options.reply_prefill.as_deref());
    let thinking_active = match &gen_params.reasoning_effort {
        ReasoningEffort::Off => false,
        ReasoningEffort::Adaptive => options.model_supports_reasoning != Some(false),
        _ => true,
    };
    let (max_tokens, effective_budget) =
        resolve_anthropic_token_budget(gen_params, thinking_active, options.model_max_output);
    let cc = anthropic_cache_control(options.anthropic_cache_1h);

    let mut obj = serde_json::Map::new();
    if has_tools && let Some(t_arr) = build_anthropic_tools(base_tools, options, &cc) {
        obj.insert("tools".to_owned(), Value::Array(t_arr));
    }
    put(&mut obj, "model", model);
    put(&mut obj, "max_tokens", max_tokens);
    // Default 5-minute ephemeral prompt caching (1.25x write / 0.1x read); omitted on one-off
    // utility calls and automatically downgraded/stripped if a proxy rejects top-level `cache_control`.
    if !options.disable_prompt_cache {
        put(&mut obj, "cache_control", cc.clone());
    }
    if !system_prompt.trim().is_empty() {
        let sys_block = if options.disable_prompt_cache {
            json!([{ "type": "text", "text": system_prompt }])
        } else {
            json!([{ "type": "text", "text": system_prompt, "cache_control": cc }])
        };
        put(&mut obj, "system", sys_block);
    }
    put(&mut obj, "messages", messages);
    put(&mut obj, "stream", true);
    if options.anthropic_server_compaction {
        put(
            &mut obj,
            "context_management",
            json!({ "edits": [{ "type": "clear_tool_uses_20250919", "exclude_tools": ["tool_search"] }] }),
        );
    }
    apply_anthropic_thinking_and_tier(&mut obj, gen_params, effective_budget, options);
    Value::Object(obj)
}

fn apply_anthropic_thinking_and_tier(
    obj: &mut serde_json::Map<String, Value>,
    gen_params: &GenerationParams,
    effective_budget: Option<u32>,
    options: &StreamRequestOptions<'_>,
) {
    let adaptive = json!({ "type": "adaptive", "display": "summarized" });
    let emitted_thinking = match &gen_params.reasoning_effort {
        // Omit `thinking` for `Off` instead of sending `{"type":"disabled"}` (rejected with 400
        // on newer always-thinking models).
        ReasoningEffort::Off => false,
        ReasoningEffort::Adaptive if options.model_supports_reasoning == Some(false) => false,
        ReasoningEffort::Adaptive => {
            put(obj, "thinking", adaptive);
            true
        }
        effort if effort.budget_tokens().is_some() => effective_budget.is_some_and(|budget| {
            put(
                obj,
                "thinking",
                json!({ "type": "enabled", "budget_tokens": budget }),
            );
            true
        }),
        effort => {
            put(obj, "thinking", adaptive);
            put(obj, "output_config", json!({ "effort": effort.as_str() }));
            true
        }
    };
    // Unconditionally honor valid Anthropic sampling parameters whenever thinking is off.
    if !emitted_thinking {
        insert_sampling_params(obj, gen_params, None, "top_p");
    }
    match options.service_tier {
        bistre_protocol::ServiceTier::Auto | bistre_protocol::ServiceTier::Flex => {}
        bistre_protocol::ServiceTier::Standard => put(obj, "service_tier", "standard_only"),
        bistre_protocol::ServiceTier::Priority | bistre_protocol::ServiceTier::Fast => {
            put(obj, "service_tier", "auto");
            put(obj, "speed", "fast");
        }
    }
}
