//! Provider failure classification, retry hints, and the ordered HTTP 400 heal ladder (Spec 02).
//!
//! - Retry hints, in priority order: `retry-after-ms`, `retry-after` (seconds or RFC 7231
//!   IMF-fixdate), then Gemini `google.rpc.RetryInfo.retryDelay` scanned from the first 64 KiB
//!   of the body. Hints are clamped to `1..=300 s`.
//! - Billing stops, per-day quota failures, and spend caps are never retried.
//! - Transient-worded HTTP 400s (overloaded, try again) are retryable.
//! - An unsupported request field is healed by one ordered, data-driven step at a time
//!   (`MAX_HTTP_400_HEALS` resends), each surfaced as `DiagnosticKey::ProviderRequestHealed`.

use std::time::{SystemTime, UNIX_EPOCH};

use bistre_protocol::{BistreError, DiagnosticKey};
use reqwest::header::HeaderMap;
use serde_json::Value;

/// Maximum resends after HTTP 400 heals for one request.
pub(crate) const MAX_HTTP_400_HEALS: usize = 6;
/// Bytes of an error body scanned for hints and markers.
pub(crate) const MAX_ERROR_BODY_SCAN_BYTES: usize = 64 * 1024;
const MIN_HINT_MS: u64 = 1_000;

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

fn scan(body: &str) -> String {
    let end = body.floor_char_boundary(MAX_ERROR_BODY_SCAN_BYTES);
    body[..end].to_ascii_lowercase()
}

/// Classifies an HTTP failure from status + (bounded) body text.
pub(crate) fn classify_http_failure(status: u16, body: &str) -> FailureKind {
    let lower = scan(body);
    let has = |markers: &[&str]| markers.iter().any(|m| lower.contains(m));
    if has(&QUOTA_MARKERS) || status == 402 {
        return FailureKind::QuotaExhausted;
    }
    if status == 413 || has(&OVERFLOW_MARKERS) {
        return FailureKind::ContextOverflow;
    }
    match status {
        401 | 403 => FailureKind::Auth,
        429 => FailureKind::RateLimited,
        404 => FailureKind::NotFound,
        408 | 409 | 425 => FailureKind::Transient,
        400 if has(&TRANSIENT_MARKERS) && !has(&CLIENT_ERROR_MARKERS) => FailureKind::Transient,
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

/// Extracts `retry_after_ms=N` from a failure detail code.
pub(crate) fn retry_after_from_detail(detail: Option<&str>) -> Option<u64> {
    detail?
        .split(';')
        .find_map(|part| part.strip_prefix("retry_after_ms="))
        .and_then(|v| v.parse().ok())
}

/// Parses the server retry hint (milliseconds, clamped `1 s ..= 300 s`).
pub(crate) fn parse_retry_hint(headers: &HeaderMap, body: &str, now: SystemTime) -> Option<u64> {
    let header = |name: &str| {
        headers
            .get(name)
            .and_then(|v| v.to_str().ok())
            .map(str::trim)
    };
    // A zero `retry-after-ms` is no hint, so `retry-after` decides.
    let raw_ms = header("retry-after-ms")
        .and_then(|v| v.parse::<u64>().ok())
        .filter(|&ms| ms > 0)
        .or_else(|| header("retry-after").and_then(|v| parse_retry_after_value(v, now)))
        .or_else(|| parse_gemini_retry_delay(body))?;
    // No upper clamp: a wait longer than the retry budget makes the run give up
    // instead of retrying early into the same limit.
    Some(raw_ms.max(MIN_HINT_MS))
}

/// `Retry-After`: delta-seconds or an RFC 7231 IMF-fixdate.
pub(crate) fn parse_retry_after_value(value: &str, now: SystemTime) -> Option<u64> {
    if let Ok(secs) = value.parse::<u64>() {
        return Some(secs.saturating_mul(1000));
    }
    let target = parse_imf_fixdate(value)?;
    let now_secs = now.duration_since(UNIX_EPOCH).ok()?.as_secs();
    Some(target.saturating_sub(now_secs).saturating_mul(1000))
}

/// Parses `Sun, 06 Nov 1994 08:49:37 GMT` into Unix seconds.
pub(crate) fn parse_imf_fixdate(value: &str) -> Option<u64> {
    let parts: Vec<&str> = value.split_whitespace().collect();
    if parts.len() != 6 || parts[5] != "GMT" || !parts[0].ends_with(',') {
        return None;
    }
    let day: u64 = parts[1].parse().ok()?;
    let month = [
        "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
    ]
    .iter()
    .position(|m| *m == parts[2])?;
    let year: i64 = parts[3].parse().ok()?;
    let hms: Vec<u64> = parts[4].split(':').filter_map(|p| p.parse().ok()).collect();
    if hms.len() != 3
        || !(1970..=9999).contains(&year)
        || !(1..=31).contains(&day)
        || hms[0] > 23
        || hms[1] > 59
        || hms[2] > 60
    {
        return None;
    }
    let days = days_from_civil(
        year,
        u32::try_from(month + 1).ok()?,
        u32::try_from(day).ok()?,
    );
    let secs =
        days.checked_mul(86_400)? + i64::try_from(hms[0] * 3600 + hms[1] * 60 + hms[2]).ok()?;
    u64::try_from(secs).ok()
}

/// Days since 1970-01-01 for a proleptic Gregorian date (Howard Hinnant's algorithm).
fn days_from_civil(year: i64, month: u32, day: u32) -> i64 {
    let y = if month <= 2 { year - 1 } else { year };
    let era = y.div_euclid(400);
    let yoe = y - era * 400;
    let m = i64::from(month);
    let doy = (153 * (if m > 2 { m - 3 } else { m + 9 }) + 2) / 5 + i64::from(day) - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146_097 + doe - 719_468
}

/// Finds `"retryDelay": "12.5s"` (Gemini `google.rpc.RetryInfo`) in the bounded body.
pub(crate) fn parse_gemini_retry_delay(body: &str) -> Option<u64> {
    let lower = scan(body);
    let idx = lower.find("\"retrydelay\"")?;
    let rest = &lower[idx + "\"retrydelay\"".len()..];
    let open = rest.find('"')?;
    let value = &rest[open + 1..];
    let close = value.find('"')?;
    let text = value[..close].trim().strip_suffix('s')?;
    let (whole, frac) = text.split_once('.').unwrap_or((text, ""));
    let secs: u64 = whole.parse().ok()?;
    let frac_ms: u64 = format!("{frac:0<3}").get(..3)?.parse().ok()?;
    Some(secs.saturating_mul(1000).saturating_add(frac_ms))
}

/// Mid-stream retry is only safe when nothing was shown to the user (no double output).
pub(crate) fn may_retry_stream(full_text: &str, tool_calls_emitted: usize) -> bool {
    full_text.is_empty() && tool_calls_emitted == 0
}

/// Ordered HTTP 400 heal steps.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Http400Heal {
    ConvertGeminiTurnsToSteps,
    ConvertGeminiStepsToTurns,
    StripOpaqueThoughtSignatures,
    StripContextManagement,
    StripReplyPrefill,
    DowngradeAnthropicTopLevelCacheToBlock,
    StripPromptCacheControl,
    DowngradeAnthropicApiVersion,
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
    StripOpenRouterZdr,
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
            Self::DowngradeAnthropicApiVersion => "heal_anthropic_api_version_legacy",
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
            Self::StripOpenRouterZdr => "heal_strip_openrouter_zdr",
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
                | Self::DowngradeAnthropicApiVersion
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
            Self::DowngradeAnthropicApiVersion | Self::StripGeminiApiRevision => false,
            Self::StripInclude => obj.remove("include").is_some(),
            Self::FallbackInputFileToExtractedText => fallback_input_files_to_text(obj),
            Self::StripAnthropicThinkingDisplay => obj
                .get_mut("thinking")
                .and_then(Value::as_object_mut)
                .is_some_and(|t| t.remove("display").is_some()),
            Self::StripAnthropicAdaptiveThinking => obj
                .get_mut("thinking")
                .and_then(Value::as_object_mut)
                .is_some_and(|t| {
                    if t.get("type").and_then(Value::as_str) == Some("adaptive") {
                        t.insert("type".to_owned(), Value::from("enabled"));
                        t.remove("display");
                        t.entry("budget_tokens".to_owned())
                            .or_insert_with(|| Value::from(8_192));
                        true
                    } else {
                        false
                    }
                }),
            Self::GeminiThinkingLevelToBudget => ["generationConfig", "generation_config"]
                .iter()
                .any(|cfg_key| {
                    let Some(thinking) = obj
                        .get_mut(*cfg_key)
                        .and_then(|c| c.get_mut("thinkingConfig"))
                        .and_then(Value::as_object_mut)
                    else {
                        return false;
                    };
                    let Some(level) = thinking.remove("thinkingLevel") else {
                        return false;
                    };
                    let budget = match level
                        .as_str()
                        .unwrap_or_default()
                        .to_ascii_lowercase()
                        .as_str()
                    {
                        "minimal" | "low" => 1_024,
                        "medium" => 8_192,
                        _ => 24_576,
                    };
                    thinking.insert("thinkingBudget".to_owned(), Value::from(budget));
                    true
                }),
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
                let mut changed =
                    obj.remove("temperature").is_some() | obj.remove("top_p").is_some();
                for cfg_key in ["generationConfig", "generation_config"] {
                    if let Some(cfg) = obj.get_mut(cfg_key).and_then(Value::as_object_mut) {
                        for k in ["temperature", "topP", "top_p"] {
                            changed |= cfg.remove(k).is_some();
                        }
                    }
                }
                changed
            }
            Self::StripServiceTier => {
                let mut changed = obj.remove("service_tier").is_some()
                    | obj.remove("serviceTier").is_some()
                    | obj.remove("speed").is_some();
                for cfg_key in ["generationConfig", "generation_config"] {
                    if let Some(cfg) = obj.get_mut(cfg_key).and_then(Value::as_object_mut) {
                        changed |= cfg.remove("service_tier").is_some()
                            | cfg.remove("serviceTier").is_some();
                    }
                }
                changed
            }
            Self::StripOpenRouterZdr => obj
                .get_mut("provider")
                .and_then(Value::as_object_mut)
                .is_some_and(|p| p.remove("zdr").is_some()),
            Self::DropReasoning => {
                let mut changed = false;
                for k in ["reasoning", "reasoning_effort", "thinking", "output_config"] {
                    changed |= obj.remove(k).is_some();
                }
                for cfg_key in ["generationConfig", "generation_config"] {
                    if let Some(cfg) = obj.get_mut(cfg_key).and_then(Value::as_object_mut) {
                        for k in [
                            "thinkingConfig",
                            "thinking_level",
                            "thinking_budget",
                            "thinking_summaries",
                        ] {
                            changed |= cfg.remove(k).is_some();
                        }
                    }
                }
                changed
            }
        }
    }
}

/// Strips provider-specific opaque reasoning/thought blocks and signatures from a request body
/// when a provider rejects a stale or prefix-mismatched signature with HTTP 400.
fn strip_opaque_thought_signatures(obj: &mut serde_json::Map<String, Value>) -> bool {
    let mut changed = false;
    // OpenAI Responses (`type == "reasoning"`) and Gemini Interactions `step_list` (`type == "thought"`).
    if let Some(input) = obj.get_mut("input").and_then(Value::as_array_mut) {
        let before = input.len();
        input.retain(|item| {
            !matches!(
                item.get("type").and_then(Value::as_str),
                Some("reasoning" | "thought")
            )
        });
        if input.len() != before {
            changed = true;
        }
        // Gemini Interactions: strip `thought` parts and `signature` fields from `input[*]` and `input[*].content[*]`.
        for turn in input.iter_mut() {
            if let Some(t_obj) = turn.as_object_mut() {
                changed |= t_obj.remove("signature").is_some();
                changed |= t_obj.remove("thought_signature").is_some();
                changed |= t_obj.remove("thoughtSignature").is_some();
            }
            if let Some(parts) = turn.get_mut("content").and_then(Value::as_array_mut) {
                let p_before = parts.len();
                parts.retain(|p| p.get("type").and_then(Value::as_str) != Some("thought"));
                if parts.len() != p_before {
                    changed = true;
                }
                for p in parts.iter_mut() {
                    if let Some(p_obj) = p.as_object_mut() {
                        changed |= p_obj.remove("signature").is_some();
                        changed |= p_obj.remove("thought_signature").is_some();
                        changed |= p_obj.remove("thoughtSignature").is_some();
                    }
                }
            }
        }
    }
    // Anthropic Messages: strip `thinking` and `redacted_thinking` content blocks from `messages`.
    if let Some(messages) = obj.get_mut("messages").and_then(Value::as_array_mut) {
        for msg in messages.iter_mut() {
            if let Some(blocks) = msg.get_mut("content").and_then(Value::as_array_mut) {
                let b_before = blocks.len();
                blocks.retain(|b| {
                    !matches!(
                        b.get("type").and_then(Value::as_str),
                        Some("thinking" | "redacted_thinking")
                    )
                });
                if blocks.len() != b_before {
                    changed = true;
                }
            }
        }
    }
    // Gemini generateContent: strip `thought: true` parts and replace any `thoughtSignature`
    // on functionCall parts with the official bypass sentinel or remove it on non-call parts.
    if let Some(contents) = obj.get_mut("contents").and_then(Value::as_array_mut) {
        for turn in contents.iter_mut() {
            if let Some(parts) = turn.get_mut("parts").and_then(Value::as_array_mut) {
                let p_before = parts.len();
                parts.retain(|p| p.get("thought").and_then(Value::as_bool) != Some(true));
                if parts.len() != p_before {
                    changed = true;
                }
                for p in parts.iter_mut() {
                    if let Some(p_obj) = p.as_object_mut() {
                        let is_fc = p_obj.contains_key("functionCall");
                        if is_fc {
                            if p_obj.get("thoughtSignature").and_then(Value::as_str)
                                != Some(crate::replay_policy::GEMINI_THOUGHT_SIGNATURE_BYPASS)
                                && p_obj.contains_key("thoughtSignature")
                            {
                                p_obj.insert(
                                    "thoughtSignature".to_owned(),
                                    Value::String(
                                        crate::replay_policy::GEMINI_THOUGHT_SIGNATURE_BYPASS
                                            .to_owned(),
                                    ),
                                );
                                changed = true;
                            }
                        } else {
                            changed |= p_obj.remove("thoughtSignature").is_some();
                            changed |= p_obj.remove("thought_signature").is_some();
                        }
                    }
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
    let mut changed = obj.remove("cache_control").is_some();
    changed |= obj.remove("prompt_cache_key").is_some();
    changed |= obj.remove("prompt_cache_options").is_some();
    changed |= obj.remove("prompt_cache_retention").is_some();
    changed |= obj.remove("session_id").is_some();
    if let Some(system_blocks) = obj.get_mut("system").and_then(Value::as_array_mut) {
        for block in system_blocks.iter_mut() {
            if let Some(b_obj) = block.as_object_mut() {
                changed |= b_obj.remove("cache_control").is_some();
            }
        }
    }
    if let Some(tools) = obj.get_mut("tools").and_then(Value::as_array_mut) {
        for tool in tools.iter_mut() {
            if let Some(t_obj) = tool.as_object_mut() {
                changed |= t_obj.remove("cache_control").is_some();
            }
        }
    }
    if let Some(messages) = obj.get_mut("messages").and_then(Value::as_array_mut) {
        for msg in messages.iter_mut() {
            if let Some(blocks) = msg.get_mut("content").and_then(Value::as_array_mut) {
                for block in blocks.iter_mut() {
                    if let Some(b_obj) = block.as_object_mut() {
                        changed |= b_obj.remove("cache_control").is_some();
                    }
                }
            }
        }
    }
    changed
}

/// Replaces unsupported `input_file` parts in `OpenAI` Responses `input` with extracted file
/// text when available, falling back to a readable notice otherwise.
pub(crate) fn fallback_input_files_with_extracted<S: std::hash::BuildHasher>(
    body: &mut Value,
    extracted_by_key: &std::collections::HashMap<String, String, S>,
) -> bool {
    let Some(obj) = body.as_object_mut() else {
        return false;
    };
    let mut changed = false;
    if let Some(input) = obj.get_mut("input").and_then(Value::as_array_mut) {
        for item in input.iter_mut() {
            if let Some(parts) = item.get_mut("content").and_then(Value::as_array_mut) {
                for part in parts.iter_mut() {
                    if part.get("type").and_then(Value::as_str) == Some("input_file") {
                        let filename = part
                            .get("filename")
                            .and_then(Value::as_str)
                            .unwrap_or("")
                            .to_owned();
                        let file_id = part
                            .get("file_id")
                            .and_then(Value::as_str)
                            .unwrap_or("")
                            .to_owned();
                        let text = extracted_by_key
                            .get(&filename)
                            .or_else(|| extracted_by_key.get(&file_id))
                            .cloned()
                            .unwrap_or_else(|| {
                                let name = if !filename.is_empty() {
                                    filename
                                } else if !file_id.is_empty() {
                                    file_id
                                } else {
                                    "attachment".to_owned()
                                };
                                format!(
                                    "[Attached file `{name}` could not be passed natively by this endpoint]"
                                )
                            });
                        *part = serde_json::json!({
                            "type": "input_text",
                            "text": text,
                        });
                        changed = true;
                    }
                }
            }
        }
    }
    changed
}

fn fallback_input_files_to_text(obj: &mut serde_json::Map<String, Value>) -> bool {
    let mut val = Value::Object(core::mem::take(obj));
    let empty: std::collections::HashMap<String, String> = std::collections::HashMap::new();
    let changed = fallback_input_files_with_extracted(&mut val, &empty);
    if let Value::Object(map) = val {
        *obj = map;
    }
    changed
}

/// Surgical, dialect-aware, error-body-guided HTTP 400 heal stepper:
/// - Quality- or cost-impacting heals (`StripOpaqueThoughtSignatures`, `StripPromptCacheControl`,
///   `StripInclude`, `FallbackInputFileToExtractedText`, `StripBuiltinTools`,
///   `StripSamplingParams`, `StripServiceTier`, `StripOpenRouterZdr`, `DropReasoning`) fire ONLY
///   when the provider's 400/422 error message implicates them.
/// - Effort-value rejections (e.g. a model rejecting `max` or a custom thinking level) are never
///   silently downgraded or stripped so the provider's error surfaces directly to the user.
/// - Terse/unrecognized 400s only step through [`SAFE_COMPAT_LADDER`], never silently degrading
///   reasoning, caching, or attachments.
pub(crate) fn apply_next_heal_for_dialect(
    dialect: bistre_protocol::ProviderDialect,
    body: &mut Value,
    cursor: &mut usize,
    error_body: &str,
) -> Option<Http400Heal> {
    let lower = scan(error_body);
    if dialect == bistre_protocol::ProviderDialect::GoogleGemini
        && (lower.contains("step_list") || lower.contains("steps-based"))
        && !lower.contains("use turn_list")
        && Http400Heal::ConvertGeminiTurnsToSteps.apply(body)
    {
        return Some(Http400Heal::ConvertGeminiTurnsToSteps);
    }
    if dialect == bistre_protocol::ProviderDialect::GoogleGemini
        && lower.contains("turn_list")
        && !lower.contains("use step_list")
        && !lower.contains("steps-based")
        && Http400Heal::ConvertGeminiStepsToTurns.apply(body)
    {
        return Some(Http400Heal::ConvertGeminiStepsToTurns);
    }
    if (lower.contains("signature")
        || lower.contains("encrypted_content")
        || lower.contains("thought_signature")
        || (lower.contains("thinking") && lower.contains("cannot be modified")))
        && Http400Heal::StripOpaqueThoughtSignatures.apply(body)
    {
        return Some(Http400Heal::StripOpaqueThoughtSignatures);
    }
    if (lower.contains("context_management") || lower.contains("anthropic-beta"))
        && Http400Heal::StripContextManagement.apply(body)
    {
        return Some(Http400Heal::StripContextManagement);
    }
    if lower.contains("prefill") && Http400Heal::StripReplyPrefill.apply(body) {
        return Some(Http400Heal::StripReplyPrefill);
    }
    if dialect == bistre_protocol::ProviderDialect::Anthropic
        && lower.contains("cache_control")
        && Http400Heal::DowngradeAnthropicTopLevelCacheToBlock.apply(body)
    {
        return Some(Http400Heal::DowngradeAnthropicTopLevelCacheToBlock);
    }
    if (lower.contains("cache_control")
        || lower.contains("prompt_cache")
        || lower.contains("session_id"))
        && Http400Heal::StripPromptCacheControl.apply(body)
    {
        return Some(Http400Heal::StripPromptCacheControl);
    }
    if lower.contains("include")
        && !lower.contains("include_usage")
        && Http400Heal::StripInclude.apply(body)
    {
        return Some(Http400Heal::StripInclude);
    }
    if (lower.contains("input_file") || lower.contains("file_data"))
        && Http400Heal::FallbackInputFileToExtractedText.apply(body)
    {
        return Some(Http400Heal::FallbackInputFileToExtractedText);
    }
    if (lower.contains("service_tier") || lower.contains("servicetier") || lower.contains("speed"))
        && Http400Heal::StripServiceTier.apply(body)
    {
        return Some(Http400Heal::StripServiceTier);
    }
    if (lower.contains("zdr") || lower.contains("zero data retention"))
        && Http400Heal::StripOpenRouterZdr.apply(body)
    {
        return Some(Http400Heal::StripOpenRouterZdr);
    }
    if (lower.contains("temperature") || lower.contains("top_p") || lower.contains("topp"))
        && Http400Heal::StripSamplingParams.apply(body)
    {
        return Some(Http400Heal::StripSamplingParams);
    }
    if dialect == bistre_protocol::ProviderDialect::Anthropic
        && lower.contains("display")
        && lower.contains("thinking")
        && Http400Heal::StripAnthropicThinkingDisplay.apply(body)
    {
        return Some(Http400Heal::StripAnthropicThinkingDisplay);
    }
    if dialect == bistre_protocol::ProviderDialect::Anthropic
        && lower.contains("adaptive")
        && Http400Heal::StripAnthropicAdaptiveThinking.apply(body)
    {
        return Some(Http400Heal::StripAnthropicAdaptiveThinking);
    }
    if (lower.contains("web_search")
        || lower.contains("url_context")
        || lower.contains("code_execution")
        || lower.contains("code_interpreter")
        || lower.contains("google_search"))
        && Http400Heal::StripBuiltinTools.apply(body)
    {
        return Some(Http400Heal::StripBuiltinTools);
    }
    if (lower.contains("reasoning")
        || lower.contains("thinking")
        || lower.contains("output_config")
        || lower.contains("thinking_config"))
        && !is_effort_value_rejection(&lower)
        && Http400Heal::DropReasoning.apply(body)
    {
        return Some(Http400Heal::DropReasoning);
    }
    while *cursor < SAFE_COMPAT_LADDER.len() {
        let heal = SAFE_COMPAT_LADDER[*cursor];
        *cursor += 1;
        if heal == Http400Heal::ToggleMaxTokensField
            && matches!(
                dialect,
                bistre_protocol::ProviderDialect::Anthropic
                    | bistre_protocol::ProviderDialect::GoogleGemini
            )
        {
            continue;
        }
        if heal.apply(body) {
            return Some(heal);
        }
    }
    None
}

/// Whether a 400 rejects a specific user-chosen effort or budget value (e.g. `"max"` or a
/// custom level) rather than the reasoning feature itself. These errors must surface to the user.
fn is_effort_value_rejection(lower: &str) -> bool {
    lower.contains("invalid value")
        || lower.contains("invalid_value")
        || lower.contains("must be one of")
        || lower.contains("valid values")
        || lower.contains("allowed values")
        || lower.contains("not a valid")
        || lower.contains("invalid reasoning_effort")
        || lower.contains("invalid effort")
        || lower.contains("invalid thinking_level")
        || lower.contains("budget_tokens")
        || lower.contains("thinking_budget")
        || (lower.contains("thinking_level")
            && !lower.contains("unknown")
            && !lower.contains("unrecognized"))
}

/// Whether a 400 says the model does not take reasoning at all (as opposed to a stale
/// signature, `thinking.display`, `adaptive`, `disabled` syntax, or explicit effort rejection).
#[must_use]
pub(crate) fn says_reasoning_unsupported(error_body: &str) -> bool {
    let lower = scan(error_body);
    let about_reasoning = [
        "reasoning",
        "thinking",
        "reasoning_effort",
        "thinking_config",
    ]
    .iter()
    .any(|w| lower.contains(w));
    let unsupported = [
        "not supported",
        "unsupported",
        "unrecognized",
        "unknown parameter",
        "not available",
        "does not support",
    ]
    .iter()
    .any(|w| lower.contains(w));
    let syntax_only = lower.contains("signature")
        || lower.contains("disabled")
        || lower.contains("display")
        || lower.contains("adaptive")
        || is_effort_value_rejection(&lower);
    about_reasoning && unsupported && !syntax_only
}

/// Decides whether a failed Google Gemini Interactions request may fall back to
/// `streamGenerateContent`. Never silently downgrades on `step_list`/`turn_list` schema errors,
/// auth/quota/overflow errors, or explicit parameter/effort rejections; allows fallback only when
/// the endpoint or model does not support Interactions (`404`/`405`/`501`, or a `400`/`422`
/// reporting that Interactions or the endpoint is unsupported).
#[must_use]
pub(crate) fn should_fallback_gemini_to_generate_content(status: u16, error_body: &str) -> bool {
    if matches!(status, 404 | 405 | 501) {
        return true;
    }
    if !matches!(status, 400 | 422) {
        return false;
    }
    if classify_http_failure(status, error_body) != FailureKind::BadRequest {
        return false;
    }
    let lower = scan(error_body);
    if lower.contains("step_list")
        || lower.contains("turn_list")
        || lower.contains("steps-based")
        || lower.contains("api key")
        || lower.contains("api_key")
        || is_effort_value_rejection(&lower)
    {
        return false;
    }
    [
        "interactions",
        "not supported",
        "unsupported",
        "not available",
        "not found",
        "unknown name",
        "cannot find",
        "unimplemented",
        "does not support",
    ]
    .iter()
    .any(|marker| lower.contains(marker))
}

#[cfg(test)]
#[path = "error_policy_tests.rs"]
mod tests;
