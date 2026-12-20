//! Provider `/models` catalog parsing and SSE/plain-JSON delta, thinking, usage, and terminal
//! frame extraction across all 4 wire dialects (`OpenAI`, Gemini, Anthropic, Custom `OpenAI`).

use bistre_protocol::{ProviderDialect, ProviderModelInfo, UsageMetrics};
use serde_json::Value;

/// Parses live `/models` JSON across Big 3 + `OpenAI`-compatible/Ollama endpoints.
pub(crate) fn parse_models_payload(
    dialect: ProviderDialect,
    body: &Value,
) -> Vec<ProviderModelInfo> {
    let mut out = Vec::new();

    match dialect {
        ProviderDialect::GoogleGemini => {
            if let Some(items) = body.get("models").and_then(Value::as_array) {
                for item in items {
                    let Some(raw_name) = item.get("name").and_then(Value::as_str) else {
                        continue;
                    };
                    let id = raw_name.strip_prefix("models/").unwrap_or(raw_name);
                    let display = item
                        .get("displayName")
                        .and_then(Value::as_str)
                        .unwrap_or(id);
                    out.push(ProviderModelInfo {
                        id: id.to_owned(),
                        display_name: display.to_owned(),
                    });
                }
            }
        }
        ProviderDialect::OpenAi | ProviderDialect::Anthropic | ProviderDialect::CustomOpenAi => {
            if let Some(items) = body.get("data").and_then(Value::as_array) {
                for item in items {
                    let Some(id) = item.get("id").and_then(Value::as_str) else {
                        continue;
                    };
                    let display = item
                        .get("display_name")
                        .and_then(Value::as_str)
                        .unwrap_or(id);
                    out.push(ProviderModelInfo {
                        id: id.to_owned(),
                        display_name: display.to_owned(),
                    });
                }
            } else if let Some(items) = body.get("models").and_then(Value::as_array) {
                for item in items {
                    let Some(id) = item
                        .get("name")
                        .or_else(|| item.get("id"))
                        .and_then(Value::as_str)
                    else {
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
            if val.get("type").and_then(Value::as_str) == Some("response.output_text.delta")
                && let Some(delta) = val.get("delta").and_then(Value::as_str)
            {
                return Some(delta.to_owned());
            }
            if let Some(chat) = extract_openai_chat_delta(val) {
                return Some(chat);
            }
            // Plain-JSON fallback (non-streaming Responses API body).
            if let Some(output) = val.get("output").and_then(Value::as_array) {
                let mut combined = String::new();
                for item in output {
                    if item.get("type").and_then(Value::as_str) != Some("message") {
                        continue;
                    }
                    if let Some(parts) = item.get("content").and_then(Value::as_array) {
                        for p in parts {
                            if p.get("type").and_then(Value::as_str) == Some("output_text")
                                && let Some(t) = p.get("text").and_then(Value::as_str)
                            {
                                combined.push_str(t);
                            }
                        }
                    }
                }
                if !combined.is_empty() {
                    return Some(combined);
                }
            }
            None
        }
        ProviderDialect::GoogleGemini => extract_gemini_delta(val),
        ProviderDialect::Anthropic => {
            if val.get("type").and_then(Value::as_str) == Some("content_block_delta")
                && val
                    .get("delta")
                    .and_then(|d| d.get("type"))
                    .and_then(Value::as_str)
                    == Some("text_delta")
            {
                return val
                    .get("delta")
                    .and_then(|d| d.get("text"))
                    .and_then(Value::as_str)
                    .map(ToOwned::to_owned);
            }
            // Plain-JSON fallback (non-streaming Messages API body).
            if val.get("type").and_then(Value::as_str) == Some("message")
                && let Some(blocks) = val.get("content").and_then(Value::as_array)
            {
                let mut combined = String::new();
                for b in blocks {
                    if b.get("type").and_then(Value::as_str) == Some("text")
                        && let Some(t) = b.get("text").and_then(Value::as_str)
                    {
                        combined.push_str(t);
                    }
                }
                if !combined.is_empty() {
                    return Some(combined);
                }
            }
            None
        }
        ProviderDialect::CustomOpenAi => extract_openai_chat_delta(val),
    }
}

/// Returns `true` when `val` is a Gemini Interactions summary/terminal frame carrying full
/// `steps` or `outputs` (which may duplicate text already streamed via `step.delta`).
pub(crate) fn is_gemini_interaction_summary_frame(val: &Value) -> bool {
    let is_delta_ev = matches!(
        val.get("event_type").and_then(Value::as_str),
        Some("step.start" | "step.delta" | "content.start" | "content.delta")
    );
    !is_delta_ev
        && (val.pointer("/interaction/steps").is_some()
            || val.pointer("/interaction/outputs").is_some()
            || val.get("steps").is_some()
            || val.get("outputs").is_some())
}

fn extract_gemini_delta(val: &Value) -> Option<String> {
    if val.get("event_type").and_then(Value::as_str) == Some("step.start")
        && let Some(step) = val.get("step")
        && step.get("type").and_then(Value::as_str) == Some("model_output")
    {
        if let Some(parts) = step.get("content").and_then(Value::as_array) {
            let mut combined = String::new();
            for p in parts {
                if p.get("type").and_then(Value::as_str) == Some("text")
                    && let Some(t) = p.get("text").and_then(Value::as_str)
                {
                    combined.push_str(t);
                }
            }
            if !combined.is_empty() {
                return Some(combined);
            }
        } else if let Some(t) = step.get("text").and_then(Value::as_str)
            && !t.is_empty()
        {
            return Some(t.to_owned());
        }
    }
    if matches!(
        val.get("event_type").and_then(Value::as_str),
        Some("step.delta" | "content.delta")
    ) && val
        .get("delta")
        .and_then(|d| d.get("type"))
        .and_then(Value::as_str)
        == Some("text")
        && let Some(text) = val
            .get("delta")
            .and_then(|d| d.get("text"))
            .and_then(Value::as_str)
    {
        return Some(text.to_owned());
    }
    if let Some(steps) = val
        .pointer("/interaction/steps")
        .or_else(|| val.get("steps"))
        .or_else(|| val.pointer("/interaction/outputs"))
        .or_else(|| val.get("outputs"))
        .and_then(Value::as_array)
    {
        let mut combined = String::new();
        for step in steps {
            let kind = step.get("type").and_then(Value::as_str);
            if kind == Some("text") {
                if let Some(t) = step.get("text").and_then(Value::as_str) {
                    combined.push_str(t);
                }
                continue;
            }
            if kind != Some("model_output") {
                continue;
            }
            if let Some(parts) = step.get("content").and_then(Value::as_array) {
                for p in parts {
                    if p.get("type").and_then(Value::as_str) == Some("text")
                        && let Some(t) = p.get("text").and_then(Value::as_str)
                    {
                        combined.push_str(t);
                    }
                }
            } else if let Some(t) = step.get("text").and_then(Value::as_str) {
                combined.push_str(t);
            }
        }
        if !combined.is_empty() {
            return Some(combined);
        }
    }
    // Transparent legacy generateContent SSE & plain-JSON format.
    // Strictly skip `"thought": true` parts so internal thoughts never leak into `full_text`.
    let parts = val
        .get("candidates")?
        .get(0)?
        .get("content")?
        .get("parts")?
        .as_array()?;
    let mut combined = String::new();
    for p in parts {
        if p.get("thought").and_then(Value::as_bool) == Some(true) {
            continue;
        }
        if let Some(t) = p.get("text").and_then(Value::as_str) {
            combined.push_str(t);
        }
    }
    (!combined.is_empty()).then_some(combined)
}

fn extract_openai_chat_delta(val: &Value) -> Option<String> {
    let choice = val.get("choices")?.get(0)?;
    choice
        .get("delta")
        .and_then(|d| d.get("content"))
        .or_else(|| choice.get("message").and_then(|m| m.get("content")))
        .and_then(Value::as_str)
        .map(ToOwned::to_owned)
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
            let kind = val.get("type").and_then(Value::as_str);
            if matches!(
                kind,
                Some("response.reasoning_summary_text.delta" | "response.reasoning_text.delta")
            ) {
                return val
                    .get("delta")
                    .and_then(Value::as_str)
                    .map(ToOwned::to_owned);
            }
            if let Some(plain) = extract_openai_plain_reasoning(val) {
                return Some(plain);
            }
            extract_openai_chat_reasoning_delta(val)
        }
        ProviderDialect::Anthropic => {
            if val.get("type").and_then(Value::as_str) == Some("content_block_delta")
                && val
                    .get("delta")
                    .and_then(|d| d.get("type"))
                    .and_then(Value::as_str)
                    == Some("thinking_delta")
            {
                return val
                    .get("delta")
                    .and_then(|d| d.get("thinking"))
                    .and_then(Value::as_str)
                    .map(ToOwned::to_owned);
            }
            if val.get("type").and_then(Value::as_str) == Some("message")
                && let Some(blocks) = val.get("content").and_then(Value::as_array)
            {
                let mut combined = String::new();
                for b in blocks {
                    if b.get("type").and_then(Value::as_str) == Some("thinking")
                        && let Some(t) = b.get("thinking").and_then(Value::as_str)
                    {
                        combined.push_str(t);
                    }
                }
                if !combined.is_empty() {
                    return Some(combined);
                }
            }
            None
        }
        ProviderDialect::GoogleGemini => extract_gemini_thinking_delta(val),
        ProviderDialect::CustomOpenAi => extract_openai_chat_reasoning_delta(val),
    }
}

fn extract_openai_plain_reasoning(val: &Value) -> Option<String> {
    let outputs = val.get("output").and_then(Value::as_array)?;
    let mut combined = String::new();
    for item in outputs {
        if item.get("type").and_then(Value::as_str) != Some("reasoning") {
            continue;
        }
        for key in ["summary", "content"] {
            if let Some(parts) = item.get(key).and_then(Value::as_array) {
                for p in parts {
                    if let Some(t) = p.get("text").and_then(Value::as_str) {
                        combined.push_str(t);
                    }
                }
            }
        }
    }
    (!combined.is_empty()).then_some(combined)
}

fn extract_gemini_thinking_delta(val: &Value) -> Option<String> {
    if val.get("event_type").and_then(Value::as_str) == Some("step.start")
        && let Some(step) = val.get("step")
        && step.get("type").and_then(Value::as_str) == Some("thought")
        && let Some(summary) = step.get("summary")
    {
        let text = crate::wire_stream_gemini::extract_gemini_thought_summary(summary);
        if !text.is_empty() {
            return Some(text);
        }
    }
    if matches!(
        val.get("event_type").and_then(Value::as_str),
        Some("step.delta" | "content.delta")
    ) && matches!(
        val.get("delta")
            .and_then(|d| d.get("type"))
            .and_then(Value::as_str),
        Some("thought_summary" | "thought")
    ) {
        return val
            .pointer("/delta/content/text")
            .or_else(|| val.pointer("/delta/text"))
            .or_else(|| val.pointer("/delta/thought"))
            .and_then(Value::as_str)
            .map(ToOwned::to_owned);
    }
    if let Some(steps) = val
        .pointer("/interaction/steps")
        .or_else(|| val.get("steps"))
        .or_else(|| val.pointer("/interaction/outputs"))
        .or_else(|| val.get("outputs"))
        .and_then(Value::as_array)
    {
        let mut combined = String::new();
        for step in steps {
            if step.get("type").and_then(Value::as_str) != Some("thought") {
                continue;
            }
            if let Some(summary) = step.get("summary") {
                combined.push_str(&crate::wire_stream_gemini::extract_gemini_thought_summary(
                    summary,
                ));
            } else if let Some(t) = step.get("text").and_then(Value::as_str) {
                combined.push_str(t);
            }
        }
        if !combined.is_empty() {
            return Some(combined);
        }
    }
    let parts = val
        .get("candidates")?
        .get(0)?
        .get("content")?
        .get("parts")?
        .as_array()?;
    let mut combined = String::new();
    for p in parts {
        if p.get("thought").and_then(Value::as_bool) == Some(true)
            && let Some(t) = p.get("text").and_then(Value::as_str)
        {
            combined.push_str(t);
        }
    }
    (!combined.is_empty()).then_some(combined)
}

/// A delta's (or plain-JSON message's) reasoning text: the plain `reasoning_content` or
/// `reasoning` string, else the readable `OpenRouter` `reasoning_details` entries, so one thought
/// is never shown twice. The redaction placeholder `OpenRouter` streams for encrypted reasoning is
/// never shown.
fn extract_openai_chat_reasoning_delta(val: &Value) -> Option<String> {
    let choice = val.get("choices")?.get(0)?;
    let holder = choice.get("delta").or_else(|| choice.get("message"))?;
    let text = match holder
        .get("reasoning_content")
        .or_else(|| holder.get("reasoning"))
        .and_then(Value::as_str)
    {
        Some(plain) => plain.to_owned(),
        None => crate::reasoning_details::readable_text(
            holder
                .get("reasoning_details")
                .and_then(Value::as_array)
                .map_or(&[][..], Vec::as_slice),
        ),
    };
    (!text.is_empty() && !crate::reasoning_details::is_placeholder(&text)).then_some(text)
}

fn merge_anthropic_usage_block(u: &Value, usage: &mut UsageMetrics) {
    if let Some(v) = u.get("input_tokens").and_then(Value::as_u64) {
        usage.input_tokens = v;
    }
    if let Some(v) = u.get("output_tokens").and_then(Value::as_u64) {
        usage.output_tokens = v;
    }
    if let Some(v) = u.get("cache_read_input_tokens").and_then(Value::as_u64) {
        usage.cached_input_tokens = v;
    }
    if let Some(v) = u.get("cache_creation_input_tokens").and_then(Value::as_u64) {
        usage.cache_creation_input_tokens = v;
    }
    if let Some(v) = u
        .get("cache_creation")
        .and_then(|c| c.get("ephemeral_1h_input_tokens"))
        .and_then(Value::as_u64)
    {
        usage.cache_creation_1h_input_tokens = v;
    }
    if let Some(v) = u
        .pointer("/server_tool_use/web_search_requests")
        .and_then(Value::as_u64)
    {
        usage.web_searches = v;
    }
    if u.get("speed")
        .and_then(Value::as_str)
        .is_some_and(|s| s.eq_ignore_ascii_case("fast"))
    {
        usage.fast_speed = true;
    }
    if let Some(tier) = u.get("service_tier").and_then(Value::as_str) {
        if tier.eq_ignore_ascii_case("priority") {
            usage.priority_tier = true;
        } else if tier.eq_ignore_ascii_case("flex") {
            usage.flex_tier = true;
        }
    }
}

/// A reply's picture and sound tokens: `OpenAI` `completion_tokens_details` or
/// `output_tokens_details` (`image_tokens`, `audio_tokens`), Gemini `candidatesTokensDetails`
/// (`modality` `IMAGE` and `AUDIO`).
fn merge_media_output_tokens(u: &Value, usage: &mut UsageMetrics) {
    if let Some(d) = u
        .get("completion_tokens_details")
        .or_else(|| u.get("output_tokens_details"))
    {
        if let Some(v) = d.get("image_tokens").and_then(Value::as_u64) {
            usage.output_image_tokens = v;
        }
        if let Some(v) = d.get("audio_tokens").and_then(Value::as_u64) {
            usage.output_audio_tokens = v;
        }
    }
    if let Some(list) = u
        .get("candidatesTokensDetails")
        .or_else(|| u.get("candidates_tokens_details"))
        .and_then(Value::as_array)
    {
        let count = |m: &str| -> u64 {
            list.iter()
                .filter(|e| e["modality"] == m)
                .filter_map(|e| {
                    e["tokenCount"]
                        .as_u64()
                        .or_else(|| e["token_count"].as_u64())
                })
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
    if let Some(v) = u
        .get("input_tokens")
        .or_else(|| u.get("prompt_tokens"))
        .and_then(Value::as_u64)
    {
        usage.input_tokens = v;
    }
    if let Some(v) = u
        .get("output_tokens")
        .or_else(|| u.get("completion_tokens"))
        .and_then(Value::as_u64)
    {
        usage.output_tokens = v;
    }
    if let Some(d) = u
        .get("input_tokens_details")
        .or_else(|| u.get("prompt_tokens_details"))
    {
        if let Some(v) = d.get("cached_tokens").and_then(Value::as_u64) {
            usage.cached_input_tokens = v;
        }
        if let Some(v) = d.get("cache_write_tokens").and_then(Value::as_u64) {
            usage.cache_creation_input_tokens = v;
        }
        if let Some(v) = d
            .get("cache_write_tokens_details")
            .and_then(|w| w.get("ttl_12h_tokens"))
            .and_then(Value::as_u64)
        {
            usage.cache_creation_1h_input_tokens = v;
        }
    }
    if let Some(v) = u
        .get("output_tokens_details")
        .or_else(|| u.get("completion_tokens_details"))
        .and_then(|d| d.get("reasoning_tokens"))
        .and_then(Value::as_u64)
    {
        usage.reasoning_tokens = v;
    }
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
            if let Some(tier) = val
                .pointer("/response/service_tier")
                .or_else(|| val.get("service_tier"))
                .and_then(Value::as_str)
            {
                if tier.eq_ignore_ascii_case("priority") {
                    usage.priority_tier = true;
                } else if tier.eq_ignore_ascii_case("flex") {
                    usage.flex_tier = true;
                }
            }
            if let Some(output) = val.pointer("/response/output").and_then(Value::as_array) {
                merge_openai_paid_calls(output, usage);
            }
            let u = val
                .get("response")
                .and_then(|r| r.get("usage"))
                .or_else(|| val.get("usage"));
            if let Some(u) = u {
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
            if let Some(u) = val.get("message").and_then(|m| m.get("usage")) {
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

fn merge_gemini_usage_frame(val: &Value, usage: &mut UsageMetrics) {
    if let Some(tier) = val
        .pointer("/interaction/service_tier")
        .or_else(|| val.get("service_tier"))
        .and_then(Value::as_str)
    {
        if tier.eq_ignore_ascii_case("priority") {
            usage.priority_tier = true;
        } else if tier.eq_ignore_ascii_case("flex") {
            usage.flex_tier = true;
        }
    }
    if let Some(queries) = val
        .pointer("/candidates/0/groundingMetadata/webSearchQueries")
        .or_else(|| val.pointer("/candidates/0/grounding_metadata/web_search_queries"))
        .and_then(Value::as_array)
    {
        let count = u64::try_from(queries.len()).unwrap_or(u64::MAX);
        usage.web_searches = usage.web_searches.max(count);
    }
    if let Some(steps) = val
        .pointer("/interaction/steps")
        .or_else(|| val.pointer("/interaction/outputs"))
        .and_then(Value::as_array)
    {
        // Count `google_search_call` / `google_search` steps once (never double-count paired
        // `google_search_call` + `google_search_result` steps for the same search).
        let call_steps = steps
            .iter()
            .filter(|s| {
                matches!(
                    s.get("type").and_then(Value::as_str),
                    Some("google_search_call" | "google_search")
                )
            })
            .count();
        let search_steps = if call_steps > 0 {
            call_steps
        } else {
            steps
                .iter()
                .filter(|s| s.get("type").and_then(Value::as_str) == Some("google_search_result"))
                .count()
        };
        if search_steps > 0 {
            let count = u64::try_from(search_steps).unwrap_or(u64::MAX);
            usage.web_searches = usage.web_searches.max(count);
        }
    }
    let u = val
        .get("usageMetadata")
        .or_else(|| val.get("usage_metadata"))
        .or_else(|| val.get("interaction").and_then(|i| i.get("usage")))
        .or_else(|| val.get("usage"));
    if let Some(u) = u {
        merge_media_output_tokens(u, usage);
        if let Some(v) = u
            .get("promptTokenCount")
            .or_else(|| u.get("total_input_tokens"))
            .or_else(|| u.get("input_tokens"))
            .and_then(Value::as_u64)
        {
            usage.input_tokens = v;
        }
        if let Some(v) = u
            .get("candidatesTokenCount")
            .or_else(|| u.get("total_output_tokens"))
            .or_else(|| u.get("output_tokens"))
            .and_then(Value::as_u64)
        {
            usage.output_tokens = v;
        }
        if let Some(v) = u
            .get("cachedContentTokenCount")
            .or_else(|| u.get("total_cached_tokens"))
            .and_then(Value::as_u64)
        {
            usage.cached_input_tokens = v;
        }
        if let Some(v) = u
            .get("thoughtsTokenCount")
            .or_else(|| u.get("total_thought_tokens"))
            .and_then(Value::as_u64)
        {
            usage.reasoning_tokens = v;
        }
        if let Some(v) = u.get("initial_input_tokens").and_then(Value::as_u64) {
            usage.initial_input_tokens = v;
        }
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
    let chat_finished = || {
        val.get("choices")
            .and_then(|c| c.get(0))
            .and_then(|c| c.get("finish_reason"))
            .is_some_and(|f| !f.is_null())
    };
    match dialect {
        ProviderDialect::OpenAi => {
            matches!(
                val.get("type").and_then(Value::as_str),
                Some("response.completed" | "response.incomplete" | "response.failed" | "error")
            ) || chat_finished()
        }
        ProviderDialect::Anthropic => matches!(
            val.get("type").and_then(Value::as_str),
            Some("message_stop" | "error")
        ),
        ProviderDialect::GoogleGemini => {
            matches!(
                val.get("event_type").and_then(Value::as_str),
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
                || val
                    .get("candidates")
                    .and_then(|c| c.get(0))
                    .and_then(|c| c.get("finishReason"))
                    .is_some_and(|f| !f.is_null())
        }
        ProviderDialect::CustomOpenAi => chat_finished(),
    }
}

/// Returns `true` for unambiguous end-of-stream frames after which no further SSE frames
/// (including trailing usage frames) can arrive, so keep-alive proxies cannot stall EOF reads.
pub(crate) fn is_hard_terminal_frame(dialect: ProviderDialect, val: &Value) -> bool {
    if val.get("error").is_some_and(Value::is_object)
        && val
            .get("type")
            .and_then(Value::as_str)
            .is_none_or(|t| t == "error")
    {
        return true;
    }
    match dialect {
        ProviderDialect::OpenAi => matches!(
            val.get("type").and_then(Value::as_str),
            Some("response.completed" | "response.incomplete" | "response.failed" | "error")
        ),
        ProviderDialect::Anthropic => matches!(
            val.get("type").and_then(Value::as_str),
            Some("message_stop" | "error")
        ),
        ProviderDialect::GoogleGemini => {
            matches!(
                val.get("event_type").and_then(Value::as_str),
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
                || (val
                    .pointer("/candidates/0/finishReason")
                    .and_then(Value::as_str)
                    .is_some_and(|r| {
                        !r.is_empty()
                            && !r.eq_ignore_ascii_case("FINISH_REASON_UNSPECIFIED")
                            && !r.eq_ignore_ascii_case("CONTINUATION")
                    })
                    && (val.get("usageMetadata").is_some() || val.get("usage_metadata").is_some()))
        }
        ProviderDialect::CustomOpenAi => false,
    }
}
