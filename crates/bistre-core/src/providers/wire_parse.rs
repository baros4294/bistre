//! Provider `/models` catalog parsing and SSE/plain-JSON delta, thinking, usage, and terminal
//! frame extraction across all 4 wire dialects (`OpenAI`, Gemini, Anthropic, Custom `OpenAI`).

use bistre_protocol::{ProviderDialect, ProviderModelInfo, UsageMetrics};
use serde_json::Value;

use crate::{json_arr, json_bool, json_str, json_u64};

fn first_u64(val: &Value, keys: &[&str]) -> Option<u64> {
    keys.iter().find_map(|k| json_u64(val, k))
}

fn set_u64(dst: &mut u64, val: Option<u64>) {
    if let Some(v) = val {
        *dst = v;
    }
}

fn apply_service_tier(tier: Option<&str>, usage: &mut UsageMetrics) {
    if let Some(tier) = tier {
        if tier.eq_ignore_ascii_case("priority") {
            usage.priority_tier = true;
        } else if tier.eq_ignore_ascii_case("flex") {
            usage.flex_tier = true;
        }
    }
}

fn push_typed_parts(parts: &[Value], expected_type: &str, text_key: &str, out: &mut String) {
    for p in parts {
        if json_str(p, "type") == Some(expected_type)
            && let Some(t) = json_str(p, text_key)
        {
            out.push_str(t);
        }
    }
}

/// Parses live `/models` JSON across Big 3 + `OpenAI`-compatible/Ollama endpoints.
pub(crate) fn parse_models_payload(
    dialect: ProviderDialect,
    body: &Value,
) -> Vec<ProviderModelInfo> {
    let mut out = Vec::new();
    match dialect {
        ProviderDialect::GoogleGemini => {
            for item in json_arr(body, "models").into_iter().flatten() {
                let Some(raw) = json_str(item, "name") else {
                    continue;
                };
                let id = raw.strip_prefix("models/").unwrap_or(raw);
                let display = json_str(item, "displayName").unwrap_or(id);
                out.push(ProviderModelInfo {
                    id: id.to_owned(),
                    display_name: display.to_owned(),
                });
            }
        }
        ProviderDialect::OpenAi | ProviderDialect::Anthropic | ProviderDialect::CustomOpenAi => {
            if let Some(items) = json_arr(body, "data") {
                for item in items {
                    let Some(id) = json_str(item, "id") else {
                        continue;
                    };
                    out.push(ProviderModelInfo {
                        id: id.to_owned(),
                        display_name: json_str(item, "display_name").unwrap_or(id).to_owned(),
                    });
                }
            } else {
                for item in json_arr(body, "models").into_iter().flatten() {
                    let Some(id) = json_str(item, "name").or_else(|| json_str(item, "id")) else {
                        continue;
                    };
                    out.push(ProviderModelInfo {
                        id: id.to_owned(),
                        display_name: id.to_owned(),
                    });
                }
            }
        }
    }

    out.sort_by(|a, b| a.id.cmp(&b.id));
    out.dedup_by(|a, b| a.id == b.id);
    out
}

/// Extracts incremental text delta (or non-streaming plain-JSON reply text) across all 4 dialects.
#[cfg(test)]
pub(crate) fn extract_sse_delta(dialect: ProviderDialect, json_str: &str) -> Option<String> {
    serde_json::from_str::<Value>(json_str).map_or(None, |val| delta_of_frame(dialect, &val))
}

/// The same, on a frame already parsed once.
pub(crate) fn delta_of_frame(dialect: ProviderDialect, val: &Value) -> Option<String> {
    match dialect {
        ProviderDialect::OpenAi => {
            if json_str(val, "type") == Some("response.output_text.delta")
                && let Some(delta) = json_str(val, "delta")
            {
                return Some(delta.to_owned());
            }
            if let Some(chat) = extract_openai_chat_delta(val) {
                return Some(chat);
            }
            // Plain-JSON fallback (non-streaming Responses API body).
            let mut combined = String::new();
            for item in json_arr(val, "output").into_iter().flatten() {
                if json_str(item, "type") == Some("message")
                    && let Some(parts) = json_arr(item, "content")
                {
                    push_typed_parts(parts, "output_text", "text", &mut combined);
                }
            }
            (!combined.is_empty()).then_some(combined)
        }
        ProviderDialect::GoogleGemini => extract_gemini_delta(val),
        ProviderDialect::Anthropic => {
            extract_anthropic_frame_content(val, "text_delta", "text", "text", "text")
        }
        ProviderDialect::CustomOpenAi => extract_openai_chat_delta(val),
    }
}

/// Returns `true` when `val` is a Gemini Interactions summary/terminal frame carrying full
/// `steps` or `outputs` (which may duplicate text already streamed via `step.delta`).
pub(crate) fn is_gemini_interaction_summary_frame(val: &Value) -> bool {
    let is_delta_ev = matches!(
        json_str(val, "event_type"),
        Some("step.start" | "step.delta" | "content.start" | "content.delta")
    );
    !is_delta_ev
        && (val.pointer("/interaction/steps").is_some()
            || val.pointer("/interaction/outputs").is_some()
            || val.get("steps").is_some()
            || val.get("outputs").is_some())
}

fn push_gemini_model_output_step(step: &Value, out: &mut String) {
    if let Some(parts) = json_arr(step, "content") {
        push_typed_parts(parts, "text", "text", out);
    } else if let Some(t) = json_str(step, "text") {
        out.push_str(t);
    }
}

fn extract_gemini_delta(val: &Value) -> Option<String> {
    let ev = json_str(val, "event_type");
    if ev == Some("step.start")
        && let Some(step) = val.get("step")
        && json_str(step, "type") == Some("model_output")
    {
        let mut combined = String::new();
        push_gemini_model_output_step(step, &mut combined);
        if !combined.is_empty() {
            return Some(combined);
        }
    }
    if matches!(ev, Some("step.delta" | "content.delta"))
        && let Some(delta) = val.get("delta")
        && json_str(delta, "type") == Some("text")
        && let Some(text) = json_str(delta, "text")
    {
        return Some(text.to_owned());
    }
    if let Some(steps) = gemini_interaction_steps(val) {
        let mut combined = String::new();
        for step in steps {
            match json_str(step, "type") {
                Some("text") => {
                    if let Some(t) = json_str(step, "text") {
                        combined.push_str(t);
                    }
                }
                Some("model_output") => push_gemini_model_output_step(step, &mut combined),
                _ => {}
            }
        }
        if !combined.is_empty() {
            return Some(combined);
        }
    }
    // Transparent legacy generateContent SSE & plain-JSON format.
    // Strictly skip `"thought": true` parts so internal thoughts never leak into `full_text`.
    gemini_candidate_parts_text(val, false)
}

fn gemini_interaction_steps(val: &Value) -> Option<&Vec<Value>> {
    val.pointer("/interaction/steps")
        .or_else(|| val.get("steps"))
        .or_else(|| val.pointer("/interaction/outputs"))
        .or_else(|| val.get("outputs"))
        .and_then(Value::as_array)
}

fn gemini_candidate_parts_text(val: &Value, want_thought: bool) -> Option<String> {
    let parts = val.pointer("/candidates/0/content/parts")?.as_array()?;
    let mut combined = String::new();
    for p in parts {
        if (json_bool(p, "thought") == Some(true)) == want_thought
            && let Some(t) = json_str(p, "text")
        {
            combined.push_str(t);
        }
    }
    (!combined.is_empty()).then_some(combined)
}

fn extract_openai_chat_delta(val: &Value) -> Option<String> {
    let choice = val.pointer("/choices/0")?;
    choice
        .pointer("/delta/content")
        .or_else(|| choice.pointer("/message/content"))
        .and_then(Value::as_str)
        .map(ToOwned::to_owned)
}

fn extract_anthropic_frame_content(
    val: &Value,
    delta_type: &str,
    delta_key: &str,
    block_type: &str,
    block_key: &str,
) -> Option<String> {
    if json_str(val, "type") == Some("content_block_delta")
        && let Some(delta) = val.get("delta")
        && json_str(delta, "type") == Some(delta_type)
    {
        return json_str(delta, delta_key).map(ToOwned::to_owned);
    }
    // Plain-JSON fallback (non-streaming Messages API body).
    if json_str(val, "type") == Some("message")
        && let Some(blocks) = json_arr(val, "content")
    {
        let mut combined = String::new();
        push_typed_parts(blocks, block_type, block_key, &mut combined);
        return (!combined.is_empty()).then_some(combined);
    }
    None
}

/// Extracts incremental reasoning/thinking deltas across `OpenAI` Responses, Anthropic, Gemini,
/// and `OpenAI`-compatible reasoning models.
#[cfg(test)]
pub(crate) fn extract_sse_thinking_delta(
    dialect: ProviderDialect,
    json_str: &str,
) -> Option<String> {
    serde_json::from_str::<Value>(json_str)
        .map_or(None, |val| thinking_delta_of_frame(dialect, &val))
}

/// The same, on a frame already parsed once.
pub(crate) fn thinking_delta_of_frame(dialect: ProviderDialect, val: &Value) -> Option<String> {
    match dialect {
        ProviderDialect::OpenAi => {
            if matches!(
                json_str(val, "type"),
                Some("response.reasoning_summary_text.delta" | "response.reasoning_text.delta")
            ) {
                return json_str(val, "delta").map(ToOwned::to_owned);
            }
            extract_openai_plain_reasoning(val).or_else(|| extract_openai_chat_reasoning_delta(val))
        }
        ProviderDialect::Anthropic => extract_anthropic_frame_content(
            val,
            "thinking_delta",
            "thinking",
            "thinking",
            "thinking",
        ),
        ProviderDialect::GoogleGemini => extract_gemini_thinking_delta(val),
        ProviderDialect::CustomOpenAi => extract_openai_chat_reasoning_delta(val),
    }
}

fn extract_openai_plain_reasoning(val: &Value) -> Option<String> {
    let mut combined = String::new();
    for item in json_arr(val, "output")? {
        if json_str(item, "type") != Some("reasoning") {
            continue;
        }
        for key in ["summary", "content"] {
            for p in json_arr(item, key).into_iter().flatten() {
                if let Some(t) = json_str(p, "text") {
                    combined.push_str(t);
                }
            }
        }
    }
    (!combined.is_empty()).then_some(combined)
}

fn extract_gemini_thinking_delta(val: &Value) -> Option<String> {
    let ev = json_str(val, "event_type");
    if ev == Some("step.start")
        && let Some(step) = val.get("step")
        && json_str(step, "type") == Some("thought")
        && let Some(summary) = step.get("summary")
    {
        let text = crate::wire_stream_gemini::extract_gemini_thought_summary(summary);
        if !text.is_empty() {
            return Some(text);
        }
    }
    if matches!(ev, Some("step.delta" | "content.delta"))
        && matches!(
            val.pointer("/delta/type").and_then(Value::as_str),
            Some("thought_summary" | "thought")
        )
    {
        return val
            .pointer("/delta/content/text")
            .or_else(|| val.pointer("/delta/text"))
            .or_else(|| val.pointer("/delta/thought"))
            .and_then(Value::as_str)
            .map(ToOwned::to_owned);
    }
    if let Some(steps) = gemini_interaction_steps(val) {
        let mut combined = String::new();
        for step in steps {
            if json_str(step, "type") != Some("thought") {
                continue;
            }
            if let Some(summary) = step.get("summary") {
                combined.push_str(&crate::wire_stream_gemini::extract_gemini_thought_summary(
                    summary,
                ));
            } else if let Some(t) = json_str(step, "text") {
                combined.push_str(t);
            }
        }
        if !combined.is_empty() {
            return Some(combined);
        }
    }
    gemini_candidate_parts_text(val, true)
}

/// A delta's (or plain-JSON message's) reasoning text: the plain `reasoning_content` or
/// `reasoning` string, else the readable `OpenRouter` `reasoning_details` entries, so one thought
/// is never shown twice. The redaction placeholder `OpenRouter` streams for encrypted reasoning is
/// never shown.
fn extract_openai_chat_reasoning_delta(val: &Value) -> Option<String> {
    let choice = val.pointer("/choices/0")?;
    let holder = choice.get("delta").or_else(|| choice.get("message"))?;
    let text = match json_str(holder, "reasoning_content").or_else(|| json_str(holder, "reasoning"))
    {
        Some(plain) => plain.to_owned(),
        None => crate::reasoning_details::readable_text(
            json_arr(holder, "reasoning_details").map_or(&[][..], Vec::as_slice),
        ),
    };
    (!text.is_empty() && !crate::reasoning_details::is_placeholder(&text)).then_some(text)
}

fn merge_anthropic_usage_block(u: &Value, usage: &mut UsageMetrics) {
    set_u64(&mut usage.input_tokens, json_u64(u, "input_tokens"));
    set_u64(&mut usage.output_tokens, json_u64(u, "output_tokens"));
    set_u64(
        &mut usage.cached_input_tokens,
        json_u64(u, "cache_read_input_tokens"),
    );
    set_u64(
        &mut usage.cache_creation_input_tokens,
        json_u64(u, "cache_creation_input_tokens"),
    );
    set_u64(
        &mut usage.cache_creation_1h_input_tokens,
        u.pointer("/cache_creation/ephemeral_1h_input_tokens")
            .and_then(Value::as_u64),
    );
    set_u64(
        &mut usage.web_searches,
        u.pointer("/server_tool_use/web_search_requests")
            .and_then(Value::as_u64),
    );
    if json_str(u, "speed").is_some_and(|s| s.eq_ignore_ascii_case("fast")) {
        usage.fast_speed = true;
    }
    apply_service_tier(json_str(u, "service_tier"), usage);
}

/// A reply's picture and sound tokens: `OpenAI` `completion_tokens_details` or
/// `output_tokens_details` (`image_tokens`, `audio_tokens`), Gemini `candidatesTokensDetails`
/// (`modality` `IMAGE` and `AUDIO`).
fn merge_media_output_tokens(u: &Value, usage: &mut UsageMetrics) {
    if let Some(d) = u
        .get("completion_tokens_details")
        .or_else(|| u.get("output_tokens_details"))
    {
        set_u64(&mut usage.output_image_tokens, json_u64(d, "image_tokens"));
        set_u64(&mut usage.output_audio_tokens, json_u64(d, "audio_tokens"));
    }
    if let Some(list) =
        json_arr(u, "candidatesTokensDetails").or_else(|| json_arr(u, "candidates_tokens_details"))
    {
        let count = |m: &str| -> u64 {
            list.iter()
                .filter(|e| e["modality"] == m)
                .filter_map(|e| first_u64(e, &["tokenCount", "token_count"]))
                .sum()
        };
        usage.output_image_tokens = count("IMAGE");
        usage.output_audio_tokens = count("AUDIO");
    }
}

/// The per-call provider tools of a finished `OpenAI` Responses reply: its `web_search_call`
/// items, and its code interpreter containers (each one session).
fn merge_openai_paid_calls(output: &[Value], usage: &mut UsageMetrics) {
    let of_type = |ty: &'static str| output.iter().filter(move |i| i["type"] == ty);
    usage.web_searches = u64::try_from(of_type("web_search_call").count()).unwrap_or(u64::MAX);
    let containers: std::collections::BTreeSet<&str> = of_type("code_interpreter_call")
        .map(|i| i["container_id"].as_str().unwrap_or_default())
        .collect();
    usage.code_sessions = u64::try_from(containers.len()).unwrap_or(u64::MAX);
}

fn merge_openai_usage_block(u: &Value, usage: &mut UsageMetrics) {
    merge_media_output_tokens(u, usage);
    set_u64(
        &mut usage.input_tokens,
        first_u64(u, &["input_tokens", "prompt_tokens"]),
    );
    set_u64(
        &mut usage.output_tokens,
        first_u64(u, &["output_tokens", "completion_tokens"]),
    );
    if let Some(d) = u
        .get("input_tokens_details")
        .or_else(|| u.get("prompt_tokens_details"))
    {
        set_u64(&mut usage.cached_input_tokens, json_u64(d, "cached_tokens"));
        set_u64(
            &mut usage.cache_creation_input_tokens,
            json_u64(d, "cache_write_tokens"),
        );
        set_u64(
            &mut usage.cache_creation_1h_input_tokens,
            d.pointer("/cache_write_tokens_details/ttl_12h_tokens")
                .and_then(Value::as_u64),
        );
    }
    set_u64(
        &mut usage.reasoning_tokens,
        u.get("output_tokens_details")
            .or_else(|| u.get("completion_tokens_details"))
            .and_then(|d| json_u64(d, "reasoning_tokens")),
    );
}

/// Extracts exact integer token counts from SSE lifecycle frames across all 4 supported dialects.
#[cfg(test)]
pub(crate) fn merge_sse_usage(dialect: ProviderDialect, json_str: &str, usage: &mut UsageMetrics) {
    if let Ok(val) = serde_json::from_str::<Value>(json_str) {
        merge_usage_of_frame(dialect, &val, usage);
    }
}

/// The same, on a frame already parsed once.
pub(crate) fn merge_usage_of_frame(
    dialect: ProviderDialect,
    val: &Value,
    usage: &mut UsageMetrics,
) {
    match dialect {
        ProviderDialect::OpenAi => {
            apply_service_tier(
                val.pointer("/response/service_tier")
                    .or_else(|| val.get("service_tier"))
                    .and_then(Value::as_str),
                usage,
            );
            if let Some(output) = val.pointer("/response/output").and_then(Value::as_array) {
                merge_openai_paid_calls(output, usage);
            }
            if let Some(u) = val.pointer("/response/usage").or_else(|| val.get("usage")) {
                merge_openai_usage_block(u, usage);
            }
        }
        ProviderDialect::Anthropic => {
            if val
                .pointer("/message/speed")
                .or_else(|| val.get("speed"))
                .and_then(Value::as_str)
                .is_some_and(|s| s.eq_ignore_ascii_case("fast"))
            {
                usage.fast_speed = true;
            }
            if let Some(u) = val.pointer("/message/usage") {
                merge_anthropic_usage_block(u, usage);
            }
            if let Some(u) = val.get("usage") {
                merge_anthropic_usage_block(u, usage);
            }
        }
        ProviderDialect::GoogleGemini => merge_gemini_usage_frame(val, usage),
        ProviderDialect::CustomOpenAi => {
            if let Some(u) = val.get("usage") {
                merge_openai_usage_block(u, usage);
            }
        }
    }
}

fn count_gemini_search_steps(steps: &[Value]) -> usize {
    let call_steps = steps
        .iter()
        .filter(|s| {
            matches!(
                json_str(s, "type"),
                Some("google_search_call" | "google_search")
            )
        })
        .count();
    if call_steps > 0 {
        call_steps
    } else {
        steps
            .iter()
            .filter(|s| json_str(s, "type") == Some("google_search_result"))
            .count()
    }
}

fn merge_gemini_usage_frame(val: &Value, usage: &mut UsageMetrics) {
    apply_service_tier(
        val.pointer("/interaction/service_tier")
            .or_else(|| val.get("service_tier"))
            .and_then(Value::as_str),
        usage,
    );
    if let Some(queries) = val
        .pointer("/candidates/0/groundingMetadata/webSearchQueries")
        .or_else(|| val.pointer("/candidates/0/grounding_metadata/web_search_queries"))
        .and_then(Value::as_array)
    {
        usage.web_searches = usage
            .web_searches
            .max(u64::try_from(queries.len()).unwrap_or(u64::MAX));
    }
    if let Some(steps) = val
        .pointer("/interaction/steps")
        .or_else(|| val.pointer("/interaction/outputs"))
        .and_then(Value::as_array)
    {
        // Count `google_search_call` / `google_search` steps once (never double-count paired
        // `google_search_call` + `google_search_result` steps for the same search).
        let search_steps = count_gemini_search_steps(steps);
        if search_steps > 0 {
            usage.web_searches = usage
                .web_searches
                .max(u64::try_from(search_steps).unwrap_or(u64::MAX));
        }
    }
    if let Some(u) = val
        .get("usageMetadata")
        .or_else(|| val.get("usage_metadata"))
        .or_else(|| val.pointer("/interaction/usage"))
        .or_else(|| val.get("usage"))
    {
        merge_media_output_tokens(u, usage);
        set_u64(
            &mut usage.input_tokens,
            first_u64(
                u,
                &["promptTokenCount", "total_input_tokens", "input_tokens"],
            ),
        );
        set_u64(
            &mut usage.output_tokens,
            first_u64(
                u,
                &[
                    "candidatesTokenCount",
                    "total_output_tokens",
                    "output_tokens",
                ],
            ),
        );
        set_u64(
            &mut usage.cached_input_tokens,
            first_u64(u, &["cachedContentTokenCount", "total_cached_tokens"]),
        );
        set_u64(
            &mut usage.reasoning_tokens,
            first_u64(u, &["thoughtsTokenCount", "total_thought_tokens"]),
        );
        set_u64(
            &mut usage.initial_input_tokens,
            json_u64(u, "initial_input_tokens"),
        );
    }
}

/// Returns `true` when `payload` is the dialect's end-of-reply marker.
#[cfg(test)]
pub(crate) fn is_terminal_event(dialect: ProviderDialect, payload: &str) -> bool {
    if payload.trim() == "[DONE]" {
        return true;
    }
    serde_json::from_str::<Value>(payload).is_ok_and(|val| is_terminal_frame(dialect, &val))
}

/// The same, on a frame already parsed once.
pub(crate) fn is_terminal_frame(dialect: ProviderDialect, val: &Value) -> bool {
    if is_provider_terminal_event(dialect, val) {
        return true;
    }
    match dialect {
        ProviderDialect::OpenAi | ProviderDialect::CustomOpenAi => val
            .pointer("/choices/0/finish_reason")
            .is_some_and(|f| !f.is_null()),
        ProviderDialect::Anthropic => false,
        ProviderDialect::GoogleGemini => val
            .pointer("/candidates/0/finishReason")
            .is_some_and(|f| !f.is_null()),
    }
}

fn is_provider_terminal_event(dialect: ProviderDialect, val: &Value) -> bool {
    match dialect {
        ProviderDialect::OpenAi => matches!(
            json_str(val, "type"),
            Some("response.completed" | "response.incomplete" | "response.failed" | "error")
        ),
        ProviderDialect::Anthropic => {
            matches!(json_str(val, "type"), Some("message_stop" | "error"))
        }
        ProviderDialect::GoogleGemini => {
            matches!(
                json_str(val, "event_type"),
                Some(
                    "interaction.completed"
                        | "interaction.complete"
                        | "interaction.requires_action"
                        | "interaction.failed"
                        | "interaction.incomplete"
                        | "interaction.requires_continuation"
                        | "error"
                )
            ) || crate::long_decode::is_gemini_continuation_frame(val)
        }
        ProviderDialect::CustomOpenAi => false,
    }
}

/// Returns `true` for unambiguous end-of-stream frames after which no further SSE frames
/// (including trailing usage frames) can arrive, so keep-alive proxies cannot stall EOF reads.
pub(crate) fn is_hard_terminal_frame(dialect: ProviderDialect, val: &Value) -> bool {
    if val.get("error").is_some_and(Value::is_object)
        && json_str(val, "type").is_none_or(|t| t == "error")
    {
        return true;
    }
    if is_provider_terminal_event(dialect, val) {
        return true;
    }
    dialect == ProviderDialect::GoogleGemini
        && val
            .pointer("/candidates/0/finishReason")
            .and_then(Value::as_str)
            .is_some_and(|r| {
                !r.is_empty()
                    && !r.eq_ignore_ascii_case("FINISH_REASON_UNSPECIFIED")
                    && !r.eq_ignore_ascii_case("CONTINUATION")
            })
        && (val.get("usageMetadata").is_some() || val.get("usage_metadata").is_some())
}
