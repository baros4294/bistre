//! Provider failure classification, retry hints, and the ordered HTTP 400 heal ladder (Spec 02).
//!
//! - Retry hints, in priority order: `retry-after-ms`, `retry-after` (seconds or RFC 7231
//!   IMF-fixdate), then Gemini `google.rpc.RetryInfo.retryDelay` scanned from the first 64 KiB
//!   of the body. Hints are clamped to `1..=300 s`.
//! - Billing stops, per-day quota failures, and spend caps are never retried.
//! - Transient-worded HTTP 400s (overloaded, try again) are retryable.
//! - An unsupported request field is healed by one ordered, data-driven step at a time
//!   (`MAX_HTTP_400_HEALS` resends), each surfaced as `DiagnosticKey::ProviderRequestHealed`.

use std::collections::HashMap;
use std::hash::BuildHasher;

use bistre_protocol::{BistreError, DiagnosticKey, ProviderDialect};
use reqwest::header::{HeaderMap, HeaderValue};
use serde_json::Value;

#[cfg(test)]
pub(crate) use crate::provider_backoff::parse_imf_fixdate;
pub(crate) use crate::provider_backoff::{parse_retry_hint, retry_after_from_detail};
use crate::providers::WireRequest;

/// Maximum resends after HTTP 400 heals for one request.
pub(crate) const MAX_HTTP_400_HEALS: usize = 6;
/// Bytes of an error body scanned for hints and markers.
pub(crate) const MAX_ERROR_BODY_SCAN_BYTES: usize = 64 * 1024;

/// Typed failure kinds driving retry decisions and jump-to-fix UI.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum FailureKind {
    Auth,
    RateLimited,
    QuotaExhausted,
    ContextOverflow,
    BadRequest,
    NotFound,
    Transient,
}

impl FailureKind {
    pub(crate) const fn diagnostic(self) -> DiagnosticKey {
        match self {
            Self::Auth => DiagnosticKey::ProviderAuthFailed,
            Self::RateLimited => DiagnosticKey::ProviderRateLimited,
            Self::QuotaExhausted => DiagnosticKey::ProviderQuotaExhausted,
            Self::ContextOverflow => DiagnosticKey::ProviderContextOverflow,
            Self::BadRequest | Self::NotFound | Self::Transient => {
                DiagnosticKey::ProviderRequestFailed
            }
        }
    }
}

const QUOTA_MARKERS: [&str; 7] = [
    "insufficient_quota",
    "billing_hard_limit_reached",
    "billing_not_active",
    "exceeded your current quota",
    "perday",
    "credit balance is too low",
    "enforced_spend_limit_reached",
];
const OVERFLOW_MARKERS: [&str; 7] = [
    "context_length_exceeded",
    "maximum context length",
    "context window",
    "prompt is too long",
    "input is too long",
    "too many tokens",
    "request_too_large",
];
const TRANSIENT_MARKERS: [&str; 7] = [
    "overloaded",
    "temporarily",
    "try again later",
    "try again in",
    "please try again later",
    "server is busy",
    "capacity",
];
/// Markers that prove an HTTP 400 is a deterministic client/schema rejection even when the
/// provider appends generic advice like "Change the request as described, then try again."
const CLIENT_ERROR_MARKERS: [&str; 8] = [
    "unknown parameter",
    "invalid argument",
    "change the request",
    "change the model",
    "choose another model",
    "not available for this model",
    "step_list",
    "turn_list",
];

fn has_any(haystack: &str, needles: &[&str]) -> bool {
    needles.iter().any(|n| haystack.contains(n))
}

fn remove_keys(obj: &mut serde_json::Map<String, Value>, keys: &[&str]) -> bool {
    let mut changed = false;
    for k in keys {
        changed |= obj.remove(*k).is_some();
    }
    changed
}

fn remove_nested_keys(
    obj: &mut serde_json::Map<String, Value>,
    parents: &[&str],
    keys: &[&str],
) -> bool {
    let mut changed = false;
    for p in parents {
        if let Some(sub) = obj.get_mut(*p).and_then(Value::as_object_mut) {
            changed |= remove_keys(sub, keys);
        }
    }
    changed
}

fn scan(body: &str) -> String {
    let end = body.floor_char_boundary(MAX_ERROR_BODY_SCAN_BYTES);
    body.get(..end).unwrap_or(body).to_ascii_lowercase()
}

/// Classifies an HTTP failure from status + (bounded) body text.
pub(crate) fn classify_http_failure(status: u16, body: &str) -> FailureKind {
    let lower = scan(body);
    if has_any(&lower, &QUOTA_MARKERS) || status == 402 {
        return FailureKind::QuotaExhausted;
    }
    if status == 413 || has_any(&lower, &OVERFLOW_MARKERS) {
        return FailureKind::ContextOverflow;
    }
    match status {
        401 | 403 => FailureKind::Auth,
        429 => FailureKind::RateLimited,
        404 => FailureKind::NotFound,
        408 | 409 | 425 => FailureKind::Transient,
        400 if has_any(&lower, &TRANSIENT_MARKERS) && !has_any(&lower, &CLIENT_ERROR_MARKERS) => {
            FailureKind::Transient
        }
        400 | 405..=412 | 414..=428 => FailureKind::BadRequest,
        _ => FailureKind::Transient,
    }
}

/// Builds the typed error, encoding the status, transient marker, and any retry hint in the detail
/// code (`http_429;retry_after_ms=30000` or `http_400;transient`) so the run loop schedules backoff.
pub(crate) fn failure_error(
    kind: FailureKind,
    status: u16,
    retry_after_ms: Option<u64>,
    reason: Option<&str>,
) -> BistreError {
    let mut detail = format!("http_{status}");
    if kind == FailureKind::Transient && status == 400 {
        detail.push_str(";transient");
    }
    if let Some(ms) = retry_after_ms {
        detail.push_str(";retry_after_ms=");
        detail.push_str(&ms.to_string());
    }
    // The provider's own words (bounded, separators removed), shown with the error.
    if let Some(reason) = reason.filter(|r| !r.is_empty()) {
        detail.push_str(";reason=");
        detail.push_str(reason);
    }
    BistreError::with_detail(kind.diagnostic(), detail)
}

/// Mid-stream retry is only safe when nothing was shown to the user (no double output).
pub(crate) fn may_retry_stream(full_text: &str, tool_calls_emitted: usize) -> bool {
    full_text.is_empty() && tool_calls_emitted == 0
}

/// Ordered HTTP 400 heal steps.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Http400Heal {
    ConvertGeminiTurnsToSteps,
    ConvertGeminiStepsToTurns,
    StripOpaqueThoughtSignatures,
    StripContextManagement,
    StripReplyPrefill,
    DowngradeAnthropicTopLevelCacheToBlock,
    StripPromptCacheControl,
    StripGeminiApiRevision,
    StripInclude,
    FallbackInputFileToExtractedText,
    StripAnthropicThinkingDisplay,
    StripAnthropicAdaptiveThinking,
    GeminiThinkingLevelToBudget,
    StripStreamOptions,
    ToggleMaxTokensField,
    StripBuiltinTools,
    StripSamplingParams,
    StripServiceTier,
    DropReasoning,
}

/// Non-degrading compatibility heals safe to try on terse/unrecognized HTTP 400/422 errors
/// without silently stripping reasoning, prompt caching, signatures, or built-in tools.
pub(crate) const SAFE_COMPAT_LADDER: [Http400Heal; 5] = [
    Http400Heal::StripContextManagement,
    Http400Heal::StripAnthropicThinkingDisplay,
    Http400Heal::GeminiThinkingLevelToBudget,
    Http400Heal::StripStreamOptions,
    Http400Heal::ToggleMaxTokensField,
];

impl Http400Heal {
    /// Stable detail code reported with `DiagnosticKey::ProviderRequestHealed`.
    pub(crate) const fn code(self) -> &'static str {
        match self {
            Self::ConvertGeminiTurnsToSteps => "heal_gemini_step_list",
            Self::ConvertGeminiStepsToTurns => "heal_gemini_turn_list",
            Self::StripOpaqueThoughtSignatures => "heal_strip_thought_signatures",
            Self::StripContextManagement => "heal_strip_context_management",
            Self::StripReplyPrefill => "heal_strip_reply_prefill",
            Self::DowngradeAnthropicTopLevelCacheToBlock => "heal_downgrade_anthropic_top_cache",
            Self::StripPromptCacheControl => "heal_strip_prompt_cache_control",
            Self::StripGeminiApiRevision => "heal_strip_gemini_api_revision",
            Self::StripInclude => "heal_strip_include",
            Self::FallbackInputFileToExtractedText => "heal_fallback_input_file",
            Self::StripAnthropicThinkingDisplay => "heal_strip_thinking_display",
            Self::StripAnthropicAdaptiveThinking => "heal_strip_adaptive_thinking",
            Self::GeminiThinkingLevelToBudget => "heal_thinking_level_to_budget",
            Self::StripStreamOptions => "heal_strip_stream_options",
            Self::ToggleMaxTokensField => "heal_toggle_max_tokens_field",
            Self::StripBuiltinTools => "heal_strip_builtin_tools",
            Self::StripSamplingParams => "heal_strip_sampling_params",
            Self::StripServiceTier => "heal_strip_service_tier",
            Self::DropReasoning => "heal_drop_reasoning",
        }
    }

    /// True when changing this field affects user-visible behavior or cost (worth an amber
    /// notice in the UI); false for pure wire-format normalizations logged quietly to Turn details.
    #[must_use]
    pub(crate) const fn is_user_visible(self) -> bool {
        !matches!(
            self,
            Self::ConvertGeminiTurnsToSteps
                | Self::ConvertGeminiStepsToTurns
                | Self::ToggleMaxTokensField
                | Self::StripContextManagement
                | Self::DowngradeAnthropicTopLevelCacheToBlock
                | Self::StripGeminiApiRevision
                | Self::StripAnthropicThinkingDisplay
                | Self::GeminiThinkingLevelToBudget
                | Self::StripStreamOptions
        )
    }

    /// Applies this heal to the JSON body; returns `true` only when the body changed.
    #[expect(
        clippy::too_many_lines,
        reason = "Ordered 14-step wire-dialect heal dispatch kept linear for auditability."
    )]
    pub(crate) fn apply(self, body: &mut Value) -> bool {
        let Some(obj) = body.as_object_mut() else {
            return false;
        };
        match self {
            Self::ConvertGeminiTurnsToSteps => obj
                .get_mut("input")
                .and_then(Value::as_array_mut)
                .is_some_and(crate::wire_history_gemini::convert_gemini_turn_list_to_step_list),
            Self::ConvertGeminiStepsToTurns => obj
                .get_mut("input")
                .and_then(Value::as_array_mut)
                .is_some_and(crate::wire_history_gemini::convert_gemini_step_list_to_turn_list),
            Self::StripOpaqueThoughtSignatures => strip_opaque_thought_signatures(obj),
            Self::StripContextManagement => obj.remove("context_management").is_some(),
            Self::StripReplyPrefill => {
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
            Self::DowngradeAnthropicTopLevelCacheToBlock => {
                downgrade_anthropic_top_level_cache(obj)
            }
            Self::StripPromptCacheControl => strip_prompt_cache_controls(obj),
            Self::StripGeminiApiRevision => false,
            Self::StripInclude => obj.remove("include").is_some(),
            Self::FallbackInputFileToExtractedText => fallback_input_files_to_text(obj),
            Self::StripAnthropicThinkingDisplay => obj
                .get_mut("thinking")
                .and_then(Value::as_object_mut)
                .is_some_and(|t| t.remove("display").is_some()),
            Self::StripAnthropicAdaptiveThinking => heal_anthropic_adaptive_and_budget(obj),
            Self::GeminiThinkingLevelToBudget => heal_gemini_thinking_level_to_budget(obj),
            Self::StripStreamOptions => obj.remove("stream_options").is_some(),
            Self::ToggleMaxTokensField => {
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
            Self::StripBuiltinTools => {
                let Some(tools) = obj.get_mut("tools").and_then(Value::as_array_mut) else {
                    return false;
                };
                let before = tools.len();
                tools.retain(|t| {
                    let Some(map) = t.as_object() else {
                        return false;
                    };
                    // Preserve Gemini generateContent function declarations.
                    if map.contains_key("functionDeclarations") {
                        return true;
                    }
                    // Strip Gemini generateContent built-in tool objects.
                    if map.contains_key("google_search")
                        || map.contains_key("url_context")
                        || map.contains_key("code_execution")
                    {
                        return false;
                    }
                    map.get("type")
                        .and_then(Value::as_str)
                        .is_none_or(|ty| ty == "function")
                });
                let changed = tools.len() != before;
                if changed && tools.is_empty() {
                    obj.remove("tools");
                }
                changed
            }
            Self::StripSamplingParams => {
                remove_keys(obj, &["temperature", "top_p"])
                    | remove_nested_keys(
                        obj,
                        &["generationConfig", "generation_config"],
                        &["temperature", "topP", "top_p"],
                    )
            }
            Self::StripServiceTier => {
                remove_keys(obj, &["service_tier", "serviceTier", "speed"])
                    | remove_nested_keys(
                        obj,
                        &["generationConfig", "generation_config"],
                        &["service_tier", "serviceTier"],
                    )
            }
            Self::DropReasoning => {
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
}

/// Converts Anthropic `thinking.type = "adaptive"` to `"enabled"` (or clamps an existing
/// `budget_tokens`) while strictly enforcing `budget_tokens < max_tokens`.
fn heal_anthropic_adaptive_and_budget(obj: &mut serde_json::Map<String, Value>) -> bool {
    let max_tokens = obj.get("max_tokens").and_then(Value::as_u64);
    let max_budget = max_tokens.map(|m| m.saturating_sub(1));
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
    let mut changed = false;
    for cfg_key in ["generationConfig", "generation_config"] {
        if let Some(thinking) = obj
            .get_mut(cfg_key)
            .and_then(|c| c.get_mut("thinkingConfig"))
            .and_then(Value::as_object_mut)
            && let Some(level) = thinking.remove("thinkingLevel")
        {
            thinking.insert(
                "thinkingBudget".to_owned(),
                Value::from(level_to_gemini_budget(&level)),
            );
            changed = true;
        }
        if let Some(cfg) = obj.get_mut(cfg_key).and_then(Value::as_object_mut)
            && let Some(level) = cfg.remove("thinking_level")
        {
            cfg.insert(
                "thinking_budget".to_owned(),
                Value::from(level_to_gemini_budget(&level)),
            );
            changed = true;
        }
    }
    changed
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

/// Strips provider-specific opaque reasoning/thought blocks and signatures from a request body
/// when a provider rejects a stale or prefix-mismatched signature with HTTP 400.
fn strip_opaque_thought_signatures(obj: &mut serde_json::Map<String, Value>) -> bool {
    let mut changed = false;
    // OpenAI Responses (`type == "reasoning"`) and Gemini Interactions `step_list` (`type == "thought"`).
    if let Some(input) = obj.get_mut("input").and_then(Value::as_array_mut) {
        changed |= retain_not_type(input, &["reasoning", "thought"]);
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
    }
    // Anthropic Messages: strip `thinking` and `redacted_thinking` blocks, drop empty text blocks
    // and empty-content messages, and disable thinking so the signature-stripped resend succeeds.
    if let Some(messages) = obj.get_mut("messages").and_then(Value::as_array_mut) {
        let mut stripped_anthropic = false;
        for blocks in messages
            .iter_mut()
            .filter_map(|m| m.get_mut("content").and_then(Value::as_array_mut))
        {
            if retain_not_type(blocks, &["thinking", "redacted_thinking"]) {
                stripped_anthropic = true;
                blocks.retain(|b| {
                    !(b.get("type").and_then(Value::as_str) == Some("text")
                        && b.get("text")
                            .and_then(Value::as_str)
                            .is_some_and(str::is_empty))
                });
            }
        }
        if stripped_anthropic {
            messages.retain(|m| {
                m.get("content")
                    .and_then(Value::as_array)
                    .is_none_or(|arr| !arr.is_empty())
            });
            obj.remove("thinking");
            obj.remove("output_config");
            changed = true;
        }
    }
    // Gemini generateContent: strip `thought: true` parts and replace any `thoughtSignature`
    // on functionCall parts with the official bypass sentinel or remove it on non-call parts.
    if let Some(contents) = obj.get_mut("contents").and_then(Value::as_array_mut) {
        let bypass = crate::replay_policy::GEMINI_THOUGHT_SIGNATURE_BYPASS;
        for parts in contents
            .iter_mut()
            .filter_map(|t| t.get_mut("parts").and_then(Value::as_array_mut))
        {
            let before = parts.len();
            parts.retain(|p| p.get("thought").and_then(Value::as_bool) != Some(true));
            changed |= parts.len() != before;
            for p_obj in parts.iter_mut().filter_map(Value::as_object_mut) {
                if p_obj.contains_key("functionCall") {
                    if p_obj.contains_key("thoughtSignature")
                        && p_obj.get("thoughtSignature").and_then(Value::as_str) != Some(bypass)
                    {
                        p_obj.insert(
                            "thoughtSignature".to_owned(),
                            Value::String(bypass.to_owned()),
                        );
                        changed = true;
                    }
                } else {
                    changed |= p_obj.remove("thoughtSignature").is_some()
                        | p_obj.remove("thought_signature").is_some();
                }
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
                last_msg.insert(
                    "content".to_owned(),
                    serde_json::json!([{ "type": "text", "text": s, "cache_control": cc }]),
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
            for item in items.iter_mut().filter_map(Value::as_object_mut) {
                changed |= item.remove("cache_control").is_some();
            }
        }
    }
    if let Some(messages) = obj.get_mut("messages").and_then(Value::as_array_mut) {
        for blocks in messages
            .iter_mut()
            .filter_map(|m| m.get_mut("content").and_then(Value::as_array_mut))
        {
            for block in blocks.iter_mut().filter_map(Value::as_object_mut) {
                changed |= block.remove("cache_control").is_some();
            }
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
    let Some(obj) = body.as_object_mut() else {
        return false;
    };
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
                        let name = if !filename.is_empty() {
                            filename
                        } else if !file_id.is_empty() {
                            file_id
                        } else {
                            "attachment"
                        };
                        format!(
                            "[Attached file `{name}` could not be passed natively by this endpoint]"
                        )
                    });
                *part = serde_json::json!({ "type": "input_text", "text": text });
                changed = true;
            }
        }
    }
    changed
}

fn fallback_input_files_to_text(obj: &mut serde_json::Map<String, Value>) -> bool {
    let mut val = Value::Object(core::mem::take(obj));
    let changed = fallback_input_files_with_extracted(&mut val, &HashMap::<String, String>::new());
    if let Value::Object(map) = val {
        *obj = map;
    }
    changed
}

/// Surgical, dialect-aware, error-body-guided HTTP 400 heal stepper.
#[cfg(test)]
pub(crate) fn apply_next_heal_for_dialect(
    dialect: ProviderDialect,
    body: &mut Value,
    cursor: &mut usize,
    error_body: &str,
) -> Option<Http400Heal> {
    let empty: HashMap<String, String> = HashMap::new();
    apply_next_heal_with_extracted(dialect, body, cursor, error_body, &empty)
}

fn targeted_http_400_heals(dialect: ProviderDialect, lower: &str) -> [(bool, Http400Heal); 16] {
    let has = |terms: &[&str]| terms.iter().any(|t| lower.contains(t));
    let gemini = dialect == ProviderDialect::GoogleGemini;
    let anthropic = dialect == ProviderDialect::Anthropic;
    [
        (
            gemini && has(&["step_list", "steps-based"]) && !lower.contains("use turn_list"),
            Http400Heal::ConvertGeminiTurnsToSteps,
        ),
        (
            gemini && lower.contains("turn_list") && !has(&["use step_list", "steps-based"]),
            Http400Heal::ConvertGeminiStepsToTurns,
        ),
        (
            has(&["signature", "encrypted_content", "thought_signature"])
                || (lower.contains("thinking") && lower.contains("cannot be modified")),
            Http400Heal::StripOpaqueThoughtSignatures,
        ),
        (
            has(&["context_management", "anthropic-beta"]),
            Http400Heal::StripContextManagement,
        ),
        (lower.contains("prefill"), Http400Heal::StripReplyPrefill),
        (
            anthropic && lower.contains("cache_control"),
            Http400Heal::DowngradeAnthropicTopLevelCacheToBlock,
        ),
        (
            has(&["cache_control", "prompt_cache", "session_id"]),
            Http400Heal::StripPromptCacheControl,
        ),
        (
            lower.contains("include") && !lower.contains("include_usage"),
            Http400Heal::StripInclude,
        ),
        (
            has(&["input_file", "file_data"]),
            Http400Heal::FallbackInputFileToExtractedText,
        ),
        (
            has(&["service_tier", "servicetier", "speed"]),
            Http400Heal::StripServiceTier,
        ),
        (
            has(&["temperature", "top_p", "topp"]),
            Http400Heal::StripSamplingParams,
        ),
        (
            anthropic && lower.contains("display") && lower.contains("thinking"),
            Http400Heal::StripAnthropicThinkingDisplay,
        ),
        (
            anthropic
                && (lower.contains("adaptive")
                    || (lower.contains("budget_tokens") && lower.contains("max_tokens"))),
            Http400Heal::StripAnthropicAdaptiveThinking,
        ),
        (
            gemini
                && lower.contains("thinking_level")
                && has(&["unknown", "unrecognized", "unsupported", "not supported"]),
            Http400Heal::GeminiThinkingLevelToBudget,
        ),
        (
            has(&[
                "web_search",
                "url_context",
                "code_execution",
                "code_interpreter",
                "google_search",
            ]),
            Http400Heal::StripBuiltinTools,
        ),
        (
            has(&["reasoning", "thinking", "output_config", "thinking_config"])
                && !is_effort_value_rejection(lower),
            Http400Heal::DropReasoning,
        ),
    ]
}

pub fn apply_next_heal_with_extracted<S: BuildHasher>(
    dialect: ProviderDialect,
    body: &mut Value,
    cursor: &mut usize,
    error_body: &str,
    extracted_files: &HashMap<String, String, S>,
) -> Option<Http400Heal> {
    apply_next_heal_classified(dialect, body, cursor, error_body, extracted_files).map(|(h, _)| h)
}

fn apply_next_heal_classified<S: BuildHasher>(
    dialect: ProviderDialect,
    body: &mut Value,
    cursor: &mut usize,
    error_body: &str,
    extracted_files: &HashMap<String, String, S>,
) -> Option<(Http400Heal, bool)> {
    let lower = scan(error_body);
    let gemini = dialect == ProviderDialect::GoogleGemini;
    let anthropic = dialect == ProviderDialect::Anthropic;
    for (matched, heal) in targeted_http_400_heals(dialect, &lower) {
        if !matched {
            continue;
        }
        let applied = if heal == Http400Heal::FallbackInputFileToExtractedText {
            fallback_input_files_with_extracted(body, extracted_files)
        } else {
            heal.apply(body)
        };
        if applied {
            return Some((heal, false));
        }
    }
    while let Some(&heal) = SAFE_COMPAT_LADDER.get(*cursor) {
        *cursor += 1;
        if heal == Http400Heal::ToggleMaxTokensField && (anthropic || gemini) {
            continue;
        }
        if heal.apply(body) {
            return Some((heal, true));
        }
    }
    None
}

pub(crate) fn strip_anthropic_beta_prefixes(headers: &mut HeaderMap, prefixes: &[&str]) -> bool {
    let Some(val) = headers.get("anthropic-beta") else {
        return false;
    };
    let Ok(raw) = val.to_str() else {
        return headers.remove("anthropic-beta").is_some();
    };
    let all: Vec<&str> = raw
        .split(',')
        .map(str::trim)
        .filter(|tok| !tok.is_empty())
        .collect();
    let kept: Vec<&str> = if prefixes.is_empty() {
        Vec::new()
    } else {
        all.iter()
            .copied()
            .filter(|tok| !prefixes.iter().any(|p| tok.starts_with(p)))
            .collect()
    };
    if kept.len() == all.len() {
        return false;
    }
    if kept.is_empty() {
        headers.remove("anthropic-beta");
    } else if let Ok(val) = HeaderValue::from_str(&kept.join(",")) {
        headers.insert("anthropic-beta", val);
    }
    true
}

pub(crate) fn log_http_status_error(
    wire: &WireRequest,
    status: u16,
    kind: FailureKind,
    body_text: &str,
) {
    let reason_preview: String = body_text.chars().take(280).collect();
    crate::diag_log::record(
        "warn",
        "http",
        &format!(
            "status={status} kind={kind:?} dialect={} url={} body={reason_preview}",
            wire.dialect.as_str(),
            crate::diag_log::sanitize_url(&wire.url)
        ),
    );
}

#[cfg(test)]
pub(crate) fn try_apply_wire_heal<S: BuildHasher>(
    wire: &mut WireRequest,
    heal_cursor: &mut usize,
    body_text: &str,
    extracted_files: &HashMap<String, String, S>,
    applied_heals: &mut Vec<String>,
    notices: &mut Vec<(DiagnosticKey, String)>,
) -> bool {
    let mut speculative = None;
    let applied = try_apply_wire_heal_step(
        wire,
        heal_cursor,
        body_text,
        extracted_files,
        applied_heals,
        &mut speculative,
        notices,
    );
    if let Some(code) = speculative {
        applied_heals.push(code);
    }
    applied
}

#[expect(
    clippy::too_many_arguments,
    reason = "Explicit heal state avoids mutating capability cache on failed speculative steps."
)]
pub(crate) fn try_apply_wire_heal_step<S: BuildHasher>(
    wire: &mut WireRequest,
    heal_cursor: &mut usize,
    body_text: &str,
    extracted_files: &HashMap<String, String, S>,
    applied_heals: &mut Vec<String>,
    pending_speculative: &mut Option<String>,
    notices: &mut Vec<(DiagnosticKey, String)>,
) -> bool {
    let Some(body) = wire.body.as_mut() else {
        return false;
    };
    let Some((heal, is_speculative)) =
        apply_next_heal_classified(wire.dialect, body, heal_cursor, body_text, extracted_files)
    else {
        return false;
    };
    match heal {
        Http400Heal::StripContextManagement => {
            strip_anthropic_beta_prefixes(&mut wire.headers, &["context-management"]);
        }
        Http400Heal::StripBuiltinTools => {
            strip_anthropic_beta_prefixes(&mut wire.headers, &["web-fetch", "code-execution"]);
        }
        Http400Heal::FallbackInputFileToExtractedText => {
            strip_anthropic_beta_prefixes(&mut wire.headers, &["files-api"]);
        }
        _ => {}
    }
    let code = if heal == Http400Heal::DropReasoning && !says_reasoning_unsupported(body_text) {
        "heal_drop_reasoning_once".to_owned()
    } else if heal == Http400Heal::ToggleMaxTokensField {
        if wire
            .body
            .as_ref()
            .and_then(|b| b.get("max_completion_tokens"))
            .is_some()
        {
            "heal_use_max_completion_tokens".to_owned()
        } else {
            "heal_use_max_tokens".to_owned()
        }
    } else {
        heal.code().to_owned()
    };
    if is_speculative {
        *pending_speculative = Some(code.clone());
    } else {
        *pending_speculative = None;
        applied_heals.push(code.clone());
    }
    if heal.is_user_visible() {
        notices.push((DiagnosticKey::ProviderRequestHealed, code.clone()));
    }
    crate::diag_log::record(
        "info",
        "heal",
        &format!("applied={code} dialect={}", wire.dialect.as_str()),
    );
    true
}

pub(crate) fn try_heal_header_error(
    wire: &mut WireRequest,
    body_text: &str,
    applied_heals: &mut Vec<String>,
) -> bool {
    let lower_err = body_text.to_ascii_lowercase();
    if wire.dialect == ProviderDialect::Anthropic && wire.headers.contains_key("anthropic-beta") {
        let mut stripped_ctx = false;
        let mut stripped_files = false;
        if lower_err.contains("context_management") || lower_err.contains("context-management") {
            stripped_ctx |=
                strip_anthropic_beta_prefixes(&mut wire.headers, &["context-management"]);
            if let Some(obj) = wire.body.as_mut().and_then(Value::as_object_mut) {
                obj.remove("context_management");
            }
        }
        if lower_err.contains("files-api") || lower_err.contains("files_api") {
            stripped_files |= strip_anthropic_beta_prefixes(&mut wire.headers, &["files-api"]);
        }
        if !stripped_ctx
            && !stripped_files
            && (lower_err.contains("anthropic-beta") || lower_err.contains("beta"))
        {
            stripped_ctx = strip_anthropic_beta_prefixes(&mut wire.headers, &[]);
            if let Some(obj) = wire.body.as_mut().and_then(Value::as_object_mut) {
                obj.remove("context_management");
            }
        }
        if stripped_ctx {
            applied_heals.push(Http400Heal::StripContextManagement.code().to_owned());
        }
        if stripped_files {
            applied_heals.push("heal_strip_files_api_beta".to_owned());
        }
        if stripped_ctx || stripped_files {
            return true;
        }
    }
    if wire.dialect == ProviderDialect::GoogleGemini
        && lower_err.contains("api-revision")
        && wire.headers.remove("Api-Revision").is_some()
    {
        applied_heals.push(Http400Heal::StripGeminiApiRevision.code().to_owned());
        return true;
    }
    false
}

pub(crate) fn should_fallback_wire(dialect: ProviderDialect, status: u16, body_text: &str) -> bool {
    match dialect {
        ProviderDialect::GoogleGemini => {
            should_fallback_gemini_to_generate_content(status, body_text)
        }
        ProviderDialect::OpenAi => matches!(status, 404 | 405 | 501),
        _ => false,
    }
}

/// Whether a 400 rejects a specific user-chosen effort or budget value (e.g. `"max"` or a
/// custom level) rather than the reasoning feature itself. These errors must surface to the user.
fn is_effort_value_rejection(lower: &str) -> bool {
    has_any(
        lower,
        &[
            "invalid value",
            "invalid_value",
            "must be one of",
            "valid values",
            "allowed values",
            "not a valid",
            "invalid reasoning_effort",
            "invalid effort",
            "invalid thinking_level",
            "budget_tokens",
            "thinking_budget",
        ],
    ) || (lower.contains("thinking_level")
        && !lower.contains("unknown")
        && !lower.contains("unrecognized"))
}

/// Whether a 400 says the model does not take reasoning at all (as opposed to a stale
/// signature, `thinking.display`, `adaptive`, `disabled` syntax, or explicit effort rejection).
#[must_use]
pub(crate) fn says_reasoning_unsupported(error_body: &str) -> bool {
    let lower = scan(error_body);
    let about = has_any(
        &lower,
        &[
            "reasoning",
            "thinking",
            "reasoning_effort",
            "thinking_config",
        ],
    );
    let unsup = has_any(
        &lower,
        &[
            "not supported",
            "unsupported",
            "unrecognized",
            "unknown parameter",
            "not available",
            "does not support",
        ],
    );
    let syntax_only = has_any(&lower, &["signature", "disabled", "display", "adaptive"])
        || is_effort_value_rejection(&lower);
    about && unsup && !syntax_only
}

/// Decides whether a failed Google Gemini Interactions request may fall back to
/// `streamGenerateContent` (only on `404`/`405`/`501`, or a `400`/`422` reporting Interactions
/// or the endpoint is unsupported).
#[must_use]
pub(crate) fn should_fallback_gemini_to_generate_content(status: u16, error_body: &str) -> bool {
    if matches!(status, 404 | 405 | 501) {
        return true;
    }
    if !matches!(status, 400 | 422)
        || classify_http_failure(status, error_body) != FailureKind::BadRequest
    {
        return false;
    }
    let lower = scan(error_body);
    if has_any(
        &lower,
        &[
            "step_list",
            "turn_list",
            "steps-based",
            "api key",
            "api_key",
        ],
    ) || is_effort_value_rejection(&lower)
    {
        return false;
    }
    has_any(
        &lower,
        &[
            "interactions",
            "not supported",
            "unsupported",
            "not available",
            "not found",
            "unknown name",
            "cannot find",
            "unimplemented",
            "does not support",
        ],
    )
}

#[cfg(test)]
#[path = "error_policy_tests.rs"]
mod tests;
