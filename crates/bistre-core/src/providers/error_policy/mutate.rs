//! JSON request body mutations applied by `Http400Heal` steps.

use std::collections::HashMap;
use std::hash::BuildHasher;

use serde_json::Value;

use super::heals::Http400Heal;

fn remove_keys(obj: &mut serde_json::Map<String, Value>, keys: &[&str]) -> bool {
    keys.iter()
        .fold(false, |acc, k| acc | obj.remove(*k).is_some())
}

fn remove_nested_keys(
    obj: &mut serde_json::Map<String, Value>,
    parents: &[&str],
    keys: &[&str],
) -> bool {
    parents.iter().fold(false, |acc, p| {
        acc | obj
            .get_mut(*p)
            .and_then(Value::as_object_mut)
            .is_some_and(|sub| remove_keys(sub, keys))
    })
}

fn strip_sig_fields(obj: &mut serde_json::Map<String, Value>) -> bool {
    remove_keys(obj, &["signature", "thought_signature", "thoughtSignature"])
}

fn retain_not_type(items: &mut Vec<Value>, dropped: &[&str]) -> bool {
    let before = items.len();
    items.retain(|v| {
        !v.get("type")
            .and_then(Value::as_str)
            .is_some_and(|t| dropped.contains(&t))
    });
    items.len() != before
}

pub(super) fn apply_body_heal(heal: Http400Heal, body: &mut Value) -> bool {
    let Some(obj) = body.as_object_mut() else {
        return false;
    };
    match heal {
        Http400Heal::ConvertGeminiTurnsToSteps => obj
            .get_mut("input")
            .and_then(Value::as_array_mut)
            .is_some_and(crate::wire_history_gemini::convert_gemini_turn_list_to_step_list),
        Http400Heal::ConvertGeminiStepsToTurns => obj
            .get_mut("input")
            .and_then(Value::as_array_mut)
            .is_some_and(crate::wire_history_gemini::convert_gemini_step_list_to_turn_list),
        Http400Heal::StripOpaqueThoughtSignatures => strip_opaque_thought_signatures(obj),
        Http400Heal::StripContextManagement => obj.remove("context_management").is_some(),
        Http400Heal::StripReplyPrefill => strip_reply_prefill(obj),
        Http400Heal::DowngradeAnthropicTopLevelCacheToBlock => {
            downgrade_anthropic_top_level_cache(obj)
        }
        Http400Heal::StripPromptCacheControl => strip_prompt_cache_controls(obj),
        Http400Heal::StripGeminiApiRevision => false,
        Http400Heal::StripInclude => obj.remove("include").is_some(),
        Http400Heal::FallbackInputFileToExtractedText => {
            fallback_input_files_map(obj, &HashMap::<String, String>::new())
        }
        Http400Heal::StripAnthropicThinkingDisplay => obj
            .get_mut("thinking")
            .and_then(Value::as_object_mut)
            .is_some_and(|t| t.remove("display").is_some()),
        Http400Heal::StripAnthropicAdaptiveThinking => heal_anthropic_adaptive_and_budget(obj),
        Http400Heal::GeminiThinkingLevelToBudget => heal_gemini_thinking_level_to_budget(obj),
        Http400Heal::StripStreamOptions => obj.remove("stream_options").is_some(),
        Http400Heal::ToggleMaxTokensField => toggle_max_tokens_field(obj),
        Http400Heal::StripBuiltinTools => strip_builtin_tools(obj),
        Http400Heal::StripSamplingParams => {
            remove_keys(obj, &["temperature", "top_p"])
                | remove_nested_keys(
                    obj,
                    &["generationConfig", "generation_config"],
                    &["temperature", "topP", "top_p"],
                )
        }
        Http400Heal::StripServiceTier => {
            remove_keys(obj, &["service_tier", "serviceTier", "speed"])
                | remove_nested_keys(
                    obj,
                    &["generationConfig", "generation_config"],
                    &["service_tier", "serviceTier"],
                )
        }
        Http400Heal::DropReasoning => {
            remove_keys(
                obj,
                &["reasoning", "reasoning_effort", "thinking", "output_config"],
            ) | remove_nested_keys(
                obj,
                &["generationConfig", "generation_config"],
                &[
                    "thinkingConfig",
                    "thinking_level",
                    "thinking_budget",
                    "thinking_summaries",
                ],
            )
        }
    }
}

fn strip_reply_prefill(obj: &mut serde_json::Map<String, Value>) -> bool {
    if let Some(msgs) = obj.get_mut("messages").and_then(Value::as_array_mut)
        && msgs
            .last()
            .and_then(|m| m.get("role"))
            .and_then(Value::as_str)
            == Some("assistant")
    {
        msgs.pop();
        true
    } else {
        false
    }
}

fn toggle_max_tokens_field(obj: &mut serde_json::Map<String, Value>) -> bool {
    if let Some(v) = obj.remove("max_completion_tokens") {
        obj.insert("max_tokens".to_owned(), v);
        true
    } else if let Some(v) = obj.remove("max_tokens") {
        obj.insert("max_completion_tokens".to_owned(), v);
        true
    } else {
        false
    }
}

fn strip_builtin_tools(obj: &mut serde_json::Map<String, Value>) -> bool {
    let Some(tools) = obj.get_mut("tools").and_then(Value::as_array_mut) else {
        return false;
    };
    let before = tools.len();
    tools.retain(|t| {
        let Some(m) = t.as_object() else { return false };
        m.contains_key("functionDeclarations")
            || (!["google_search", "url_context", "code_execution"]
                .iter()
                .any(|k| m.contains_key(*k))
                && m.get("type")
                    .and_then(Value::as_str)
                    .is_none_or(|ty| ty == "function"))
    });
    let changed = tools.len() != before;
    if changed && tools.is_empty() {
        obj.remove("tools");
    }
    changed
}

/// Converts Anthropic `thinking.type = "adaptive"` to `"enabled"` (or clamps an existing
/// `budget_tokens`) while strictly enforcing `budget_tokens < max_tokens`.
fn heal_anthropic_adaptive_and_budget(obj: &mut serde_json::Map<String, Value>) -> bool {
    let max_budget = obj
        .get("max_tokens")
        .and_then(Value::as_u64)
        .map(|m| m.saturating_sub(1));
    let mut changed = false;
    let mut remove_thinking = false;
    if let Some(t) = obj.get_mut("thinking").and_then(Value::as_object_mut) {
        if t.get("type").and_then(Value::as_str) == Some("adaptive") {
            let budget = max_budget.map_or(8_192, |cap| 8_192_u64.min(cap));
            if budget == 0 {
                remove_thinking = true;
            } else {
                t.insert("type".to_owned(), Value::from("enabled"));
                t.remove("display");
                t.insert("budget_tokens".to_owned(), Value::from(budget));
            }
            changed = true;
        } else if let (Some(cur), Some(cap)) =
            (t.get("budget_tokens").and_then(Value::as_u64), max_budget)
            && cur > cap
        {
            if cap == 0 {
                remove_thinking = true;
            } else {
                t.insert("budget_tokens".to_owned(), Value::from(cap));
            }
            changed = true;
        }
    }
    if remove_thinking {
        obj.remove("thinking");
        obj.remove("output_config");
    }
    changed
}

fn level_to_gemini_budget(level: &Value) -> u64 {
    match level
        .as_str()
        .unwrap_or_default()
        .to_ascii_lowercase()
        .as_str()
    {
        "minimal" | "low" => 1_024,
        "medium" => 8_192,
        _ => 24_576,
    }
}

/// Rewrites both classic `generationConfig.thinkingConfig.thinkingLevel` AND Gemini Interactions
/// `generation_config.thinking_level` into their corresponding numeric budget fields.
fn heal_gemini_thinking_level_to_budget(obj: &mut serde_json::Map<String, Value>) -> bool {
    let rewrite = |map: &mut serde_json::Map<String, Value>, from: &str, to: &str| -> bool {
        let Some(level) = map.remove(from) else {
            return false;
        };
        map.insert(to.to_owned(), Value::from(level_to_gemini_budget(&level)));
        true
    };
    let mut changed = false;
    for cfg_key in ["generationConfig", "generation_config"] {
        if let Some(thinking) = obj
            .get_mut(cfg_key)
            .and_then(|c| c.get_mut("thinkingConfig"))
            .and_then(Value::as_object_mut)
        {
            changed |= rewrite(thinking, "thinkingLevel", "thinkingBudget");
        }
        if let Some(cfg) = obj.get_mut(cfg_key).and_then(Value::as_object_mut) {
            changed |= rewrite(cfg, "thinking_level", "thinking_budget");
        }
    }
    changed
}

/// Strips provider-specific opaque reasoning/thought blocks and signatures from a request body
/// when a provider rejects a stale or prefix-mismatched signature with HTTP 400.
fn strip_opaque_thought_signatures(obj: &mut serde_json::Map<String, Value>) -> bool {
    strip_input_signatures(obj)
        | strip_anthropic_thinking_blocks(obj)
        | strip_gemini_thought_signatures(obj)
}

fn strip_input_signatures(obj: &mut serde_json::Map<String, Value>) -> bool {
    let Some(input) = obj.get_mut("input").and_then(Value::as_array_mut) else {
        return false;
    };
    let mut changed = retain_not_type(input, &["reasoning", "thought"]);
    for turn in input.iter_mut() {
        if let Some(t_obj) = turn.as_object_mut() {
            changed |= strip_sig_fields(t_obj);
        }
        if let Some(parts) = turn.get_mut("content").and_then(Value::as_array_mut) {
            changed |= retain_not_type(parts, &["thought"]);
            for p_obj in parts.iter_mut().filter_map(Value::as_object_mut) {
                changed |= strip_sig_fields(p_obj);
            }
        }
    }
    changed
}

fn strip_anthropic_thinking_blocks(obj: &mut serde_json::Map<String, Value>) -> bool {
    let Some(messages) = obj.get_mut("messages").and_then(Value::as_array_mut) else {
        return false;
    };
    let mut stripped = false;
    for blocks in messages
        .iter_mut()
        .filter_map(|m| m.get_mut("content").and_then(Value::as_array_mut))
    {
        if retain_not_type(blocks, &["thinking", "redacted_thinking"]) {
            stripped = true;
            blocks.retain(|b| {
                !(b.get("type").and_then(Value::as_str) == Some("text")
                    && b.get("text")
                        .and_then(Value::as_str)
                        .is_some_and(str::is_empty))
            });
        }
    }
    if !stripped {
        return false;
    }
    messages.retain(|m| {
        m.get("content")
            .and_then(Value::as_array)
            .is_none_or(|arr| !arr.is_empty())
    });
    obj.remove("thinking");
    obj.remove("output_config");
    true
}

fn strip_gemini_thought_signatures(obj: &mut serde_json::Map<String, Value>) -> bool {
    let Some(contents) = obj.get_mut("contents").and_then(Value::as_array_mut) else {
        return false;
    };
    let bypass = crate::replay_policy::GEMINI_THOUGHT_SIGNATURE_BYPASS;
    let mut changed = false;
    for parts in contents
        .iter_mut()
        .filter_map(|t| t.get_mut("parts").and_then(Value::as_array_mut))
    {
        let before = parts.len();
        parts.retain(|p| p.get("thought").and_then(Value::as_bool) != Some(true));
        changed |= parts.len() != before;
        for p_obj in parts.iter_mut().filter_map(Value::as_object_mut) {
            if !p_obj.contains_key("functionCall") {
                changed |= strip_sig_fields(p_obj);
            } else if p_obj.contains_key("thoughtSignature")
                && p_obj.get("thoughtSignature").and_then(Value::as_str) != Some(bypass)
            {
                p_obj.insert(
                    "thoughtSignature".to_owned(),
                    Value::String(bypass.to_owned()),
                );
                changed = true;
            }
        }
    }
    changed
}

/// Replaces Anthropic top-level `cache_control` (rejected by Amazon Bedrock `bedrock-runtime`)
/// with an explicit block-level `cache_control` on the trailing message content block.
fn downgrade_anthropic_top_level_cache(obj: &mut serde_json::Map<String, Value>) -> bool {
    let Some(cc) = obj.remove("cache_control") else {
        return false;
    };
    if let Some(messages) = obj.get_mut("messages").and_then(Value::as_array_mut)
        && let Some(last_msg) = messages.last_mut().and_then(Value::as_object_mut)
    {
        match last_msg.get_mut("content") {
            Some(Value::String(text)) if !text.is_empty() => {
                let s = core::mem::take(text);
                let mut block = serde_json::Map::with_capacity(3);
                block.insert("type".to_owned(), Value::String("text".to_owned()));
                block.insert("text".to_owned(), Value::String(s));
                block.insert("cache_control".to_owned(), cc);
                last_msg.insert(
                    "content".to_owned(),
                    Value::Array(vec![Value::Object(block)]),
                );
            }
            Some(Value::Array(blocks)) => {
                if let Some(block) = blocks.iter_mut().rev().find_map(|b| {
                    let b_obj = b.as_object_mut()?;
                    let ty = b_obj.get("type").and_then(Value::as_str).unwrap_or("");
                    (!matches!(ty, "thinking" | "redacted_thinking")).then_some(b_obj)
                }) {
                    block.entry("cache_control".to_owned()).or_insert(cc);
                }
            }
            _ => {}
        }
    }
    true
}

/// Strips prompt caching directives (`cache_control`, `prompt_cache_key`, `prompt_cache_options`,
/// `session_id`) when a gateway or older model endpoint rejects caching fields with HTTP 400.
fn strip_prompt_cache_controls(obj: &mut serde_json::Map<String, Value>) -> bool {
    let strip_arr = |arr: &mut [Value]| {
        arr.iter_mut()
            .filter_map(Value::as_object_mut)
            .fold(false, |acc, item| {
                acc | item.remove("cache_control").is_some()
            })
    };
    let mut changed = remove_keys(
        obj,
        &[
            "cache_control",
            "prompt_cache_key",
            "prompt_cache_options",
            "prompt_cache_retention",
            "session_id",
        ],
    );
    for array_key in ["system", "tools"] {
        if let Some(items) = obj.get_mut(array_key).and_then(Value::as_array_mut) {
            changed |= strip_arr(items);
        }
    }
    if let Some(messages) = obj.get_mut("messages").and_then(Value::as_array_mut) {
        for blocks in messages
            .iter_mut()
            .filter_map(|m| m.get_mut("content").and_then(Value::as_array_mut))
        {
            changed |= strip_arr(blocks);
        }
    }
    changed
}

/// Replaces unsupported `input_file` parts in `OpenAI` Responses `input` with extracted file
/// text when available, falling back to a readable notice otherwise.
pub(crate) fn fallback_input_files_with_extracted<S: BuildHasher>(
    body: &mut Value,
    extracted_by_key: &HashMap<String, String, S>,
) -> bool {
    body.as_object_mut()
        .is_some_and(|obj| fallback_input_files_map(obj, extracted_by_key))
}

fn fallback_input_files_map<S: BuildHasher>(
    obj: &mut serde_json::Map<String, Value>,
    extracted_by_key: &HashMap<String, String, S>,
) -> bool {
    let mut changed = false;
    if let Some(input) = obj.get_mut("input").and_then(Value::as_array_mut) {
        for parts in input
            .iter_mut()
            .filter_map(|item| item.get_mut("content").and_then(Value::as_array_mut))
        {
            for part in parts.iter_mut() {
                if part.get("type").and_then(Value::as_str) != Some("input_file") {
                    continue;
                }
                let filename = part.get("filename").and_then(Value::as_str).unwrap_or("");
                let file_id = part.get("file_id").and_then(Value::as_str).unwrap_or("");
                let text = extracted_by_key
                    .get(filename)
                    .or_else(|| extracted_by_key.get(file_id))
                    .cloned()
                    .unwrap_or_else(|| {
                        let name = [filename, file_id, "attachment"]
                            .into_iter()
                            .find(|s| !s.is_empty())
                            .unwrap_or("attachment");
                        format!(
                            "[Attached file `{name}` could not be passed natively by this endpoint]"
                        )
                    });
                let mut replacement = serde_json::Map::with_capacity(2);
                replacement.insert("type".to_owned(), Value::String("input_text".to_owned()));
                replacement.insert("text".to_owned(), Value::String(text));
                *part = Value::Object(replacement);
                changed = true;
            }
        }
    }
    changed
}
