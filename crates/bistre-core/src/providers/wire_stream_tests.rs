//! Unit tests for `wire_stream`.

use super::*;
use crate::tps_metrics::compute_decode_tokens;

/// `OpenAI` Responses repeats a `function_call` in `response.completed` after
/// `output_item.done`. It must be captured once, or the tool (a shell command, an edit, an
/// MCP call) runs twice.
#[test]
fn a_function_call_repeated_in_response_completed_is_captured_once() {
    let mut st = StreamState::default();
    let item = r#"{"type":"function_call","id":"fc_1","call_id":"call_42","name":"shell","arguments":"{\"command\":\"echo hi\"}"}"#;
    let frames = [
        format!(r#"{{"type":"response.output_item.done","item":{item}}}"#),
        format!(
            r#"{{"type":"response.completed","response":{{"id":"resp_1","output":[{item}]}}}}"#
        ),
    ];
    for f in &frames {
        st.handle_payload(ProviderDialect::OpenAi, f, &mut |_| {}, &mut |_| {});
    }
    st.finalize(ProviderDialect::OpenAi);
    let ids: Vec<&str> = st
        .out
        .tool_calls
        .iter()
        .map(|c| c.call_id.as_str())
        .collect();
    assert_eq!(ids, ["call_42"], "one call, not a renamed duplicate");
}

/// Two different provider ids that sanitize to the same text stay two calls.
#[test]
fn distinct_raw_ids_that_sanitize_alike_stay_distinct() {
    let mut st = StreamState::default();
    for raw in ["call.1", "call:1"] {
        let item = format!(
            r#"{{"type":"function_call","call_id":"{raw}","name":"read","arguments":"{{}}"}}"#
        );
        let frame = format!(r#"{{"type":"response.output_item.done","item":{item}}}"#);
        st.handle_payload(ProviderDialect::OpenAi, &frame, &mut |_| {}, &mut |_| {});
    }
    assert_eq!(st.out.tool_calls.len(), 2);
}

#[test]
fn captures_anthropic_thinking_signature_and_redacted_thinking_and_tool_use() {
    let mut st = StreamState::default();
    let frames = [
        r#"{"type":"message_start","message":{"id":"msg_123"}}"#,
        r#"{"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}}"#,
        r#"{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"plan A"}}"#,
        r#"{"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"sig_part1"}}"#,
        r#"{"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"_part2"}}"#,
        r#"{"type":"content_block_stop","index":0}"#,
        r#"{"type":"content_block_start","index":1,"content_block":{"type":"redacted_thinking","data":"opaque_redacted_1"}}"#,
        r#"{"type":"content_block_stop","index":1}"#,
        r#"{"type":"content_block_start","index":2,"content_block":{"type":"tool_use","id":"toolu_01","name":"read"}}"#,
        r#"{"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":"{\"path\":\"a.rs\"}"}}"#,
        r#"{"type":"content_block_stop","index":2}"#,
        r#"{"type":"message_stop"}"#,
    ];
    for f in frames {
        st.handle_payload(ProviderDialect::Anthropic, f, &mut |_| {}, &mut |_| {});
    }
    st.finalize(ProviderDialect::Anthropic);
    assert_eq!(st.out.provider_response_id.as_deref(), Some("msg_123"));
    assert_eq!(
        st.out.reasoning_blocks,
        [
            ReasoningBlock::AnthropicThinking {
                thinking: "plan A".to_owned(),
                signature: "sig_part1_part2".to_owned(),
            },
            ReasoningBlock::AnthropicRedactedThinking {
                data: "opaque_redacted_1".to_owned(),
            },
        ]
    );
    assert_eq!(st.out.tool_calls.len(), 1);
    assert_eq!(
        st.out
            .tool_calls
            .first()
            .map(|c| (c.name.as_str(), c.call_id.as_str())),
        Some(("read", "toolu_01"))
    );
}

#[test]
fn captures_openai_encrypted_reasoning_and_function_call() {
    let mut st = StreamState::default();
    let frames = [
        r#"{"type":"response.created","response":{"id":"resp_99"}}"#,
        r#"{"type":"response.output_item.done","item":{"id":"rs_1","type":"reasoning","summary":[{"type":"summary_text","text":"checked"}],"encrypted_content":"enc_blob_xyz"}}"#,
        r#"{"type":"response.output_item.added","item":{"id":"fc_1","type":"function_call","call_id":"call_42","name":"grep"}}"#,
        r#"{"type":"response.function_call_arguments.delta","item_id":"fc_1","delta":"{\"pattern\":\"WAL\"}"}"#,
        r#"{"type":"response.output_item.done","item":{"id":"fc_1","type":"function_call","status":"completed","call_id":"call_42","name":"grep","arguments":"{\"pattern\":\"WAL\"}"}}"#,
        r#"{"type":"response.completed","response":{"id":"resp_99","output":[]}}"#,
    ];
    for f in frames {
        st.handle_payload(ProviderDialect::OpenAi, f, &mut |_| {}, &mut |_| {});
    }
    st.finalize(ProviderDialect::OpenAi);
    assert_eq!(st.out.provider_response_id.as_deref(), Some("resp_99"));
    assert_eq!(st.out.reasoning_blocks.len(), 1);
    assert!(matches!(
        st.out.reasoning_blocks.first(),
        Some(ReasoningBlock::OpenAiReasoning { id, encrypted_content, .. })
        if id == "rs_1" && encrypted_content == "enc_blob_xyz"
    ));
    assert_eq!(st.out.tool_calls.len(), 1);
    assert_eq!(
        st.out
            .tool_calls
            .first()
            .map(|c| (c.call_id.as_str(), c.name.as_str())),
        Some(("call_42", "grep"))
    );
}

#[test]
fn captures_gemini_thought_signature_and_function_call() {
    let mut st = StreamState::default();
    let frame = r#"{"candidates":[{"content":{"parts":[{"thought":true,"text":"thinking","thoughtSignature":"gem_sig_77"},{"functionCall":{"id":"fc_g1","name":"glob","args":{"pattern":"*.rs"}},"thoughtSignature":"gem_sig_77"}]},"finishReason":"STOP"}]}"#;
    st.handle_payload(
        ProviderDialect::GoogleGemini,
        frame,
        &mut |_| {},
        &mut |_| {},
    );
    st.finalize(ProviderDialect::GoogleGemini);
    assert_eq!(st.out.full_text, "");
    assert_eq!(st.out.thinking_text, "thinking");
    assert_eq!(st.out.reasoning_blocks.len(), 1);
    assert_eq!(st.out.tool_calls.len(), 1);
    assert_eq!(
        st.out
            .tool_calls
            .first()
            .and_then(|c| c.thought_signature.as_deref()),
        Some("gem_sig_77")
    );
}

fn run(dialect: ProviderDialect, frames: &[&str]) -> (StreamState, Vec<String>) {
    let mut st = StreamState::default();
    let mut shown = Vec::new();
    for f in frames {
        st.handle_payload(dialect, f, &mut |_| {}, &mut |t| shown.push(t.to_owned()));
    }
    st.finalize(dialect);
    (st, shown)
}

/// `OpenRouter` streams the same thought twice (plain `reasoning` and `reasoning_details`): the
/// details are kept raw, joined by index, in one opaque block, and the thought is shown once.
#[test]
fn openrouter_reasoning_details_are_kept_raw_and_shown_once() -> Result<(), serde_json::Error> {
    let (st, shown) = run(
        ProviderDialect::CustomOpenAi,
        &[
            r#"{"choices":[{"delta":{"reasoning":"Plan","reasoning_details":[{"type":"reasoning.text","index":0,"format":"anthropic-claude-v1","text":"Plan"}]}}]}"#,
            r#"{"choices":[{"delta":{"reasoning":" more","reasoning_details":[{"type":"reasoning.text","index":0,"text":" more"}]}}]}"#,
            r#"{"choices":[{"delta":{"reasoning_details":[{"type":"reasoning.text","index":0,"signature":"sig"}]}}]}"#,
            r#"{"choices":[{"delta":{"reasoning_details":[{"type":"reasoning.encrypted","index":1,"id":"tool_1","format":"google-gemini-v1","data":"ENC"}]}}]}"#,
            r#"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"tool_1","type":"function","function":{"name":"read","arguments":"{}"}}]}}]}"#,
            r#"{"choices":[{"delta":{},"finish_reason":"tool_calls"}]}"#,
        ],
    );
    assert_eq!(st.out.thinking_text, "Plan more");
    assert_eq!(shown.concat(), "Plan more");
    assert_eq!(
        st.out.reasoning_blocks,
        [ReasoningBlock::OpenRouterDetails {
            details: vec![
                crate::replay_policy::RawJsonValue::from_raw_str(
                    r#"{"format":"anthropic-claude-v1","index":0,"signature":"sig","text":"Plan more","type":"reasoning.text"}"#,
                )?,
                crate::replay_policy::RawJsonValue::from_raw_str(
                    r#"{"data":"ENC","format":"google-gemini-v1","id":"tool_1","index":1,"type":"reasoning.encrypted"}"#,
                )?,
            ],
        }]
    );
    assert_eq!(
        st.out.tool_calls.first().map(|c| c.call_id.as_str()),
        Some("tool_1")
    );
    Ok(())
}

/// Encrypted reasoning streams a `[REDACTED]` placeholder: it is never shown; a delta with
/// only readable details shows their text.
#[test]
fn the_redacted_placeholder_is_never_shown() {
    let (st, shown) = run(
        ProviderDialect::CustomOpenAi,
        &[
            r#"{"choices":[{"delta":{"reasoning":"[REDACTED]","reasoning_details":[{"type":"reasoning.encrypted","index":0,"data":"X"}]}}]}"#,
            r#"{"choices":[{"delta":{"reasoning_details":[{"type":"reasoning.summary","index":1,"summary":"Sum"}]}}]}"#,
        ],
    );
    assert_eq!(shown, ["Sum"]);
    assert_eq!(st.out.thinking_text, "Sum");
}

/// Responses tool calls from a gateway that omits item ids stay separate: they are keyed by
/// `output_index`, which every streaming event carries.
#[test]
fn responses_calls_without_ids_stay_separate_by_output_index() {
    let (st, _) = run(
        ProviderDialect::OpenAi,
        &[
            r#"{"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","name":"read"}}"#,
            r#"{"type":"response.output_item.added","output_index":1,"item":{"type":"function_call","name":"grep"}}"#,
            r#"{"type":"response.function_call_arguments.delta","output_index":0,"delta":"{\"path\":\"a\"}"}"#,
            r#"{"type":"response.function_call_arguments.delta","output_index":1,"delta":"{\"pattern\":\"b\"}"}"#,
            r#"{"type":"response.output_item.done","output_index":0,"item":{"type":"function_call","status":"completed","name":"read","arguments":"{\"path\":\"a\"}"}}"#,
            r#"{"type":"response.output_item.done","output_index":1,"item":{"type":"function_call","status":"completed","name":"grep","arguments":"{\"pattern\":\"b\"}"}}"#,
        ],
    );
    let calls: Vec<(&str, &str)> = st
        .out
        .tool_calls
        .iter()
        .map(|c| (c.name.as_str(), c.arguments_json.as_str()))
        .collect();
    assert_eq!(
        calls,
        [("read", r#"{"path":"a"}"#), ("grep", r#"{"pattern":"b"}"#)]
    );
}

/// A gateway that resends the whole function name on every chunk never doubles it; a name
/// split over chunks still joins.
#[test]
fn a_resent_chat_function_name_is_not_doubled() {
    let (st, _) = run(
        ProviderDialect::CustomOpenAi,
        &[
            r#"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"grep","arguments":""}}]}}]}"#,
            r#"{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"name":"grep","arguments":"{}"}}]}}]}"#,
            r#"{"choices":[{"delta":{"tool_calls":[{"index":1,"id":"c2","function":{"name":"re","arguments":""}}]}}]}"#,
            r#"{"choices":[{"delta":{"tool_calls":[{"index":1,"function":{"name":"ad","arguments":"{}"}}]}}]}"#,
            r#"{"choices":[{"delta":{},"finish_reason":"tool_calls"}]}"#,
        ],
    );
    let names: Vec<&str> = st.out.tool_calls.iter().map(|c| c.name.as_str()).collect();
    assert_eq!(names, ["grep", "read"]);
}

#[test]
fn slow_ttft_preserves_full_elapsed_and_separate_decode_window() {
    use std::time::{Duration, Instant};

    let t0 = Instant::now();
    let mut st = StreamState {
        started_at: Some(t0),
        ..StreamState::default()
    };
    // 30 s TTFT followed by a 1.5 s multi-chunk decode burst.
    st.mark_output_token_at(t0 + Duration::from_secs(30));
    st.mark_output_token_at(t0 + Duration::from_millis(30_750));
    st.mark_output_token_at(t0 + Duration::from_millis(31_500));
    st.finalize_timing_at(t0 + Duration::from_millis(31_600));

    assert_eq!(st.out.usage.first_token_ms, 30_000);
    assert_eq!(st.out.decode_ms, 1_500);
    assert_eq!(st.out.elapsed_ms, 31_600);
    assert_eq!(st.out.output_chunks, 3);
    assert!(
        u64::try_from(st.out.elapsed_ms).unwrap_or(0)
            >= st.out.usage.first_token_ms + st.out.decode_ms
    );
}

#[test]
fn hot_delta_marking_avoids_per_delta_clock_and_derives_decode_span_at_finalize() {
    use std::time::{Duration, Instant};

    let t0 = Instant::now();
    let mut st = StreamState {
        started_at: Some(t0),
        ..StreamState::default()
    };
    st.mark_thinking_token("step 1");
    st.mark_thinking_token("step 2");
    st.mark_visible_token("hello");
    st.mark_visible_token(" world");
    assert!(st.first_token_at.is_some());
    assert!(st.first_visible_at.is_some());
    assert!(st.last_token_at.is_none());
    assert!(st.last_visible_at.is_none());

    let end = st
        .first_visible_at
        .map_or(t0, |t| t + Duration::from_millis(250));
    st.finalize_timing_at(end);
    assert_eq!(st.out.output_chunks, 4);
    assert_eq!(st.out.visible_chunks, 2);
    assert!(st.out.decode_ms >= 250);
    assert_eq!(st.out.visible_decode_ms, 250);
}

#[test]
fn decode_tokens_respect_dialect_and_hidden_reasoning() {
    let usage = UsageMetrics {
        output_tokens: 200,
        reasoning_tokens: 800,
        ..UsageMetrics::default()
    };
    // Gemini output_tokens excludes thoughtsTokenCount.
    assert_eq!(
        compute_decode_tokens(ProviderDialect::GoogleGemini, &usage, true),
        (1_000, 1_000)
    );
    assert_eq!(
        compute_decode_tokens(ProviderDialect::GoogleGemini, &usage, false),
        (1_000, 200)
    );

    // OpenAI / Anthropic / CustomOpenAi output_tokens includes reasoning_tokens.
    let inclusive = UsageMetrics {
        output_tokens: 1_000,
        reasoning_tokens: 800,
        ..UsageMetrics::default()
    };
    for dialect in [
        ProviderDialect::OpenAi,
        ProviderDialect::Anthropic,
        ProviderDialect::CustomOpenAi,
    ] {
        assert_eq!(
            compute_decode_tokens(dialect, &inclusive, true),
            (1_000, 1_000)
        );
        assert_eq!(
            compute_decode_tokens(dialect, &inclusive, false),
            (1_000, 200)
        );
    }
}

#[test]
fn tool_only_stream_marks_output_chunks_and_first_token() {
    let (st, _) = run(
        ProviderDialect::OpenAi,
        &[
            r#"{"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","id":"fc_1","name":"read"}}"#,
            r#"{"type":"response.function_call_arguments.delta","output_index":0,"delta":"{\"path\":"}"#,
            r#"{"type":"response.function_call_arguments.delta","output_index":0,"delta":"\"a.rs\"}"}"#,
        ],
    );
    assert_eq!(st.out.output_chunks, 2);
}

/// Regression test for Gemini Interactions streaming function calls: `step.start` carries
/// `step.id`, `step.name`, and placeholder `"arguments": {}`, while `step.delta` (`arguments_delta`)
/// carries only top-level `index` with no `id`/`step_id`. Both must merge into the same call slot
/// and preserve the thought signature across `finalize()`.
#[test]
fn gemini_interactions_streamed_arguments_merge_by_index_and_keep_thought_signature() {
    let (st, _) = run(
        ProviderDialect::GoogleGemini,
        &[
            r#"{"event_type":"step.start","index":0,"step":{"type":"thought","signature":"sig_gem_99"}}"#,
            r#"{"event_type":"step.delta","index":0,"delta":{"type":"thought_summary","content":{"type":"text","text":"Fetching the repo."}}}"#,
            r#"{"event_type":"step.stop","index":0}"#,
            r#"{"event_type":"step.start","index":1,"step":{"type":"function_call","id":"un6k8t18","name":"web_fetch","arguments":{}}}"#,
            r#"{"event_type":"step.delta","index":1,"delta":{"type":"arguments_delta","arguments":"{\"url\":"}}"#,
            r#"{"event_type":"step.delta","index":1,"delta":{"type":"arguments_delta","arguments":"\"https://github.com/baros4294/bistre\"}"}}"#,
            r#"{"event_type":"step.stop","index":1}"#,
            r#"{"event_type":"step.start","index":2,"step":{"type":"function_call","id":"call_shell_2","name":"shell","arguments":{}}}"#,
            r#"{"event_type":"step.delta","index":2,"delta":{"type":"arguments","partial_arguments":"{\"command\":\"git status\"}"}}"#,
            r#"{"event_type":"step.stop","index":2}"#,
            r#"{"event_type":"interaction.requires_action","interaction":{"id":"int_1","status":"requires_action"}}"#,
        ],
    );
    let calls: Vec<(&str, &str, &str, Option<&str>)> = st
        .out
        .tool_calls
        .iter()
        .map(|c| {
            (
                c.call_id.as_str(),
                c.name.as_str(),
                c.arguments_json.as_str(),
                c.thought_signature.as_deref(),
            )
        })
        .collect();
    assert_eq!(
        calls,
        [
            (
                "un6k8t18",
                "web_fetch",
                r#"{"url":"https://github.com/baros4294/bistre"}"#,
                Some("sig_gem_99"),
            ),
            (
                "call_shell_2",
                "shell",
                r#"{"command":"git status"}"#,
                Some("sig_gem_99"),
            ),
        ]
    );
    assert_eq!(st.out.finish, Some(FinishKind::ToolUse));
}

#[test]
fn gemini_interactions_handles_prepopulated_step_start_string_args_and_empty_summary_reconcile() {
    // 1. step.start already carries full arguments object; interaction.completed repeats call with `{}`.
    let (st1, _) = run(
        ProviderDialect::GoogleGemini,
        &[
            r#"{"event_type":"step.start","index":0,"step":{"type":"function_call","id":"fc_a","name":"web_fetch","arguments":{"url":"https://example.com"}}}"#,
            r#"{"event_type":"interaction.completed","interaction":{"id":"int_2","steps":[{"type":"function_call","id":"fc_a","name":"web_fetch","arguments":{}}]}}"#,
        ],
    );
    let first_args = |st: &StreamState| -> Value {
        let Some(c) = st.out.tool_calls.first() else {
            return Value::Null;
        };
        let Ok(v) = serde_json::from_str(&c.arguments_json) else {
            return Value::Null;
        };
        v
    };
    assert_eq!(st1.out.tool_calls.len(), 1);
    assert_eq!(
        first_args(&st1).get("url"),
        Some(&serde_json::json!("https://example.com"))
    );

    // 2. Gateway sends arguments as an already-encoded JSON string on content.delta function_call
    // (must not double-encode into a quoted string).
    let (st2, _) = run(
        ProviderDialect::GoogleGemini,
        &[
            r#"{"event_type":"content.delta","index":0,"delta":{"type":"function_call","id":"fc_b","name":"shell","arguments":"{\"command\":\"ls\"}"}}"#,
            r#"{"event_type":"interaction.completed","interaction":{"id":"int_3","status":"requires_action"}}"#,
        ],
    );
    assert_eq!(st2.out.tool_calls.len(), 1);
    assert_eq!(
        first_args(&st2).get("command"),
        Some(&serde_json::json!("ls"))
    );
    assert_eq!(st2.out.finish, Some(FinishKind::ToolUse));

    // 3. Gateway sends index on step.start and only step_id (without index) on step.delta.
    let (st3, _) = run(
        ProviderDialect::GoogleGemini,
        &[
            r#"{"event_type":"step.start","index":3,"step":{"type":"function_call","id":"ktr5aysg","name":"web_fetch","arguments":{}}}"#,
            r#"{"event_type":"step.delta","step_id":"ktr5aysg","delta":{"type":"arguments_delta","arguments":"{\"url\":\"https://example.org\"}"}}"#,
            r#"{"event_type":"interaction.completed","interaction":{"id":"int_4","status":"requires_action"}}"#,
        ],
    );
    assert_eq!(st3.out.tool_calls.len(), 1);
    assert_eq!(
        first_args(&st3).get("url"),
        Some(&serde_json::json!("https://example.org"))
    );
}

#[test]
fn gemini_terminal_completed_outputs_merge_full_args_and_signature_before_slot_drain() {
    // 1. step.start has empty arguments and no signature; interaction.completed steps supplies both.
    let (st1, _) = run(
        ProviderDialect::GoogleGemini,
        &[
            r#"{"event_type":"step.start","index":0,"step":{"type":"function_call","id":"fc_comp_1","name":"read","arguments":{}}}"#,
            r#"{"event_type":"interaction.completed","interaction":{"id":"int_c1","steps":[{"type":"function_call","id":"fc_comp_1","name":"read","arguments":{"path":"src/main.rs"},"thought_signature":"sig_completed_1"}]}}"#,
        ],
    );
    assert_eq!(st1.out.tool_calls.len(), 1);
    assert_eq!(
        st1.out.tool_calls.first().map(|c| (
            c.call_id.as_str(),
            c.name.as_str(),
            c.arguments_json.as_str(),
            c.thought_signature.as_deref(),
        )),
        Some((
            "fc_comp_1",
            "read",
            r#"{"path":"src/main.rs"}"#,
            Some("sig_completed_1"),
        ))
    );

    // 2. step.start has signature and empty args; terminal outputs supplies full args without signature.
    let (st2, _) = run(
        ProviderDialect::GoogleGemini,
        &[
            r#"{"event_type":"step.start","index":0,"step":{"type":"function_call","id":"fc_comp_2","name":"grep","arguments":{},"thought_signature":"sig_start_2"}}"#,
            r#"{"event_type":"interaction.completed","interaction":{"id":"int_c2","outputs":[{"type":"function_call","id":"fc_comp_2","name":"grep","arguments":{"pattern":"fn main"}}]}}"#,
        ],
    );
    assert_eq!(st2.out.tool_calls.len(), 1);
    assert_eq!(
        st2.out.tool_calls.first().map(|c| (
            c.call_id.as_str(),
            c.name.as_str(),
            c.arguments_json.as_str(),
            c.thought_signature.as_deref(),
        )),
        Some((
            "fc_comp_2",
            "grep",
            r#"{"pattern":"fn main"}"#,
            Some("sig_start_2"),
        ))
    );
}

#[test]
fn gemini_terminal_requires_action_outputs_merge_and_drain_unmerged_slots() {
    // 1. step.start has empty args and no signature; interaction.requires_action outputs supplies both.
    let (st1, _) = run(
        ProviderDialect::GoogleGemini,
        &[
            r#"{"event_type":"step.start","index":0,"step":{"type":"function_call","id":"fc_req_1","name":"web_fetch","arguments":{}}}"#,
            r#"{"event_type":"interaction.requires_action","interaction":{"id":"int_r1","status":"requires_action","outputs":[{"type":"function_call","id":"fc_req_1","name":"web_fetch","arguments":{"url":"https://example.com"},"thought_signature":"sig_req_1"}]}}"#,
        ],
    );
    assert_eq!(st1.out.tool_calls.len(), 1);
    assert_eq!(
        st1.out.tool_calls.first().map(|c| (
            c.call_id.as_str(),
            c.name.as_str(),
            c.arguments_json.as_str(),
            c.thought_signature.as_deref(),
        )),
        Some((
            "fc_req_1",
            "web_fetch",
            r#"{"url":"https://example.com"}"#,
            Some("sig_req_1"),
        ))
    );
    assert_eq!(st1.out.finish, Some(FinishKind::ToolUse));

    // 2. interaction.requires_action with no outputs/steps still drains pending streamed calls.
    let (st2, _) = run(
        ProviderDialect::GoogleGemini,
        &[
            r#"{"event_type":"step.start","index":0,"step":{"type":"function_call","id":"fc_req_2","name":"shell","arguments":{}}}"#,
            r#"{"event_type":"step.delta","index":0,"delta":{"type":"arguments_delta","arguments":"{\"command\":\"pwd\"}"}}"#,
            r#"{"event_type":"interaction.requires_action","interaction":{"id":"int_r2","status":"requires_action"}}"#,
        ],
    );
    assert_eq!(st2.out.tool_calls.len(), 1);
    assert_eq!(
        st2.out.tool_calls.first().map(|c| (
            c.call_id.as_str(),
            c.name.as_str(),
            c.arguments_json.as_str(),
            c.thought_signature.as_deref(),
        )),
        Some(("fc_req_2", "shell", r#"{"command":"pwd"}"#, None))
    );
    assert_eq!(st2.out.finish, Some(FinishKind::ToolUse));
}

#[test]
fn openai_responses_handles_sequence_numbers_and_suppresses_duplicates() {
    let f1 = r#"{"type":"response.output_text.delta","sequence_number":1,"item_id":"msg_1","output_index":0,"content_index":0,"delta":"Hello"}"#;
    let f2 = r#"{"type":"response.output_text.delta","sequence_number":2,"item_id":"msg_1","output_index":0,"content_index":0,"delta":" world"}"#;

    let mut st = StreamState::default();
    let mut emitted = Vec::new();
    for frame in [f1, f1, f2, f1] {
        st.handle_payload(
            ProviderDialect::OpenAi,
            frame,
            &mut |d| emitted.push(d.to_owned()),
            &mut |_| {},
        );
    }
    st.finalize(ProviderDialect::OpenAi);
    assert_eq!(emitted, ["Hello", " world"]);
    assert_eq!(st.out.full_text, "Hello world");
    assert_eq!(st.out.last_sequence_number, Some(2));
    assert_eq!(
        st.dialect
            .openai()
            .and_then(|acc| acc.highest_sequence_number),
        Some(2)
    );
}

#[test]
fn gemini_deduplicates_event_ids_and_terminal_summaries() {
    let d1 = r#"{"event_type":"step.delta","event_id":"ev_1","index":0,"delta":{"type":"thought","thought":"plan "}}"#;
    let d2 = r#"{"event_type":"step.delta","id":"ev_2","index":0,"delta":{"type":"thought","thought":"done"}}"#;
    let t1 = r#"{"event_type":"step.delta","event_id":"ev_3","index":1,"delta":{"type":"text","text":"Hello"}}"#;
    let t2 = r#"{"event_type":"content.delta","id":"ev_4","index":1,"delta":{"type":"text","text":" world"}}"#;
    let summary = r#"{"event_type":"interaction.completed","event_id":"ev_5","interaction":{"id":"int_9","status":"completed","steps":[{"type":"thought","text":"plan done"},{"type":"text","text":"Hello world"}]}}"#;

    let mut st = StreamState::default();
    let mut text_deltas = Vec::new();
    let mut thought_deltas = Vec::new();
    for frame in [d1, d1, d2, t1, t1, t2, t2, summary] {
        st.handle_payload(
            ProviderDialect::GoogleGemini,
            frame,
            &mut |d| text_deltas.push(d.to_owned()),
            &mut |t| thought_deltas.push(t.to_owned()),
        );
    }
    st.finalize(ProviderDialect::GoogleGemini);
    assert_eq!(thought_deltas, ["plan ", "done"]);
    assert_eq!(text_deltas, ["Hello", " world"]);
    assert_eq!(st.out.thinking_text, "plan done");
    assert_eq!(st.out.full_text, "Hello world");
    assert_eq!(st.out.provider_response_id.as_deref(), Some("int_9"));
    assert_eq!(st.out.last_event_id.as_deref(), Some("ev_5"));
}

#[test]
fn gemini_structural_metadata_frames_preserve_ids_and_continuation_token() {
    let with_interaction_id = r#"{"event_type":"step.delta","interaction_id":"int_bg_1","status":"in_progress","delta":{"type":"text","text":"Hi"}}"#;
    let with_cont_token = r#"{"candidates":[{"content":{"parts":[{"text":" there"}]},"continuationToken":"tok_abc_123"}]}"#;

    let mut st = StreamState::default();
    for frame in [with_interaction_id, with_cont_token] {
        st.handle_payload(
            ProviderDialect::GoogleGemini,
            frame,
            &mut |_| {},
            &mut |_| {},
        );
    }
    st.finalize(ProviderDialect::GoogleGemini);
    assert_eq!(st.out.full_text, "Hi there");
    assert_eq!(st.out.provider_response_id.as_deref(), Some("int_bg_1"));
}

#[test]
fn stream_state_captures_finish_usage_and_billed_tier() {
    let mut st = StreamState::default();
    let stream = [
        r#"{"service_tier":"default","choices":[{"index":0,"delta":{"content":"Hello"},"finish_reason":null}],"usage":null}"#,
        r#"{"service_tier":"priority","choices":[{"index":0,"delta":{"content":" world"},"finish_reason":"stop"}],"usage":{"prompt_tokens":12,"completion_tokens":2}}"#,
    ];
    for frame in stream {
        st.handle_payload(ProviderDialect::OpenAi, frame, &mut |_| {}, &mut |_| {});
    }
    st.finalize(ProviderDialect::OpenAi);
    assert_eq!(st.out.full_text, "Hello world");
    assert_eq!(st.out.finish, Some(FinishKind::Stop));
    assert!(st.out.usage.priority_tier);
    assert_eq!(st.out.usage.input_tokens, 12);
    assert_eq!(st.out.usage.output_tokens, 2);
}

#[test]
fn anthropic_plain_json_thinking_and_mixed_content_blocks_stay_isolated() {
    use crate::wire_parse::{extract_sse_delta, extract_sse_thinking_delta};

    let thinking_only = r#"{"type":"message","content":[{"type":"thinking","thinking":"step 1; "},{"type":"thinking","thinking":"step 2"}]}"#;
    assert_eq!(
        extract_sse_thinking_delta(ProviderDialect::Anthropic, thinking_only).as_deref(),
        Some("step 1; step 2")
    );
    assert_eq!(
        extract_sse_delta(ProviderDialect::Anthropic, thinking_only),
        None
    );

    let mixed = r#"{"type":"message","content":[{"type":"thinking","thinking":"plan A"},{"type":"text","text":"Hello, "},{"type":"thinking","thinking":" + B"},{"type":"text","text":"world!"}]}"#;
    assert_eq!(
        extract_sse_thinking_delta(ProviderDialect::Anthropic, mixed).as_deref(),
        Some("plan A + B")
    );
    assert_eq!(
        extract_sse_delta(ProviderDialect::Anthropic, mixed).as_deref(),
        Some("Hello, world!")
    );

    let empty_delta = r#"{"type":"content_block_delta","delta":{"type":"text_delta","text":""}}"#;
    assert_eq!(
        extract_sse_delta(ProviderDialect::Anthropic, empty_delta).as_deref(),
        Some("")
    );
    let empty_thinking_delta =
        r#"{"type":"content_block_delta","delta":{"type":"thinking_delta","thinking":""}}"#;
    assert_eq!(
        extract_sse_thinking_delta(ProviderDialect::Anthropic, empty_thinking_delta).as_deref(),
        Some("")
    );

    let empty_message = r#"{"type":"message","content":[{"type":"text","text":""},{"type":"thinking","thinking":""}]}"#;
    assert_eq!(
        extract_sse_delta(ProviderDialect::Anthropic, empty_message),
        None
    );
    assert_eq!(
        extract_sse_thinking_delta(ProviderDialect::Anthropic, empty_message),
        None
    );
}

#[test]
fn anthropic_delta_requires_both_frame_and_delta_type() {
    use crate::wire_parse::{extract_sse_delta, extract_sse_thinking_delta};

    let wrong_frame_type =
        r#"{"type":"message_delta","delta":{"type":"text_delta","text":"ignored"}}"#;
    assert_eq!(
        extract_sse_delta(ProviderDialect::Anthropic, wrong_frame_type),
        None
    );

    let wrong_delta_type = r#"{"type":"content_block_delta","delta":{"type":"other_delta","text":"ignored","thinking":"ignored"}}"#;
    assert_eq!(
        extract_sse_delta(ProviderDialect::Anthropic, wrong_delta_type),
        None
    );
    assert_eq!(
        extract_sse_thinking_delta(ProviderDialect::Anthropic, wrong_delta_type),
        None
    );
}

#[test]
fn plain_json_fallbacks_mark_terminal_preserve_finish_usage()
-> Result<(), Box<dyn std::error::Error>> {
    let run_plain =
        |dialect: ProviderDialect, body: &str| -> Result<StreamState, Box<dyn std::error::Error>> {
            let mut sse = crate::sse::SseFramer::new();
            let mut frames = sse.push_frames(body.as_bytes())?;
            frames.extend(sse.finish_frames());
            let mut st = StreamState::default();
            for frame in &frames {
                st.handle_frame(dialect, frame, &mut |_| {}, &mut |_| {});
            }
            crate::long_decode::finish_stream(dialect, &mut st)?;
            Ok(st)
        };

    let anth_null =
        serde_json::json!({"id":"msg_0","type":"message","stop_reason":null,"content":[]});
    assert!(!crate::wire_parse::is_terminal_frame(
        ProviderDialect::Anthropic,
        &anth_null
    ));

    let anth = run_plain(
        ProviderDialect::Anthropic,
        r#"{"id":"msg_1","type":"message","stop_reason":"max_tokens","content":[{"type":"text","text":"cut"}],"usage":{"input_tokens":10,"output_tokens":5}}"#,
    )?;
    assert!(anth.terminal.is_seen());
    assert!(!anth.out.is_interrupted());
    assert_eq!(anth.out.finish, Some(FinishKind::Length));

    let oai = run_plain(
        ProviderDialect::OpenAi,
        r#"{"id":"resp_1","object":"response","status":"completed","output":[{"type":"web_search_call","id":"ws_1","status":"completed"},{"type":"message","content":[{"type":"output_text","text":"found"}]}],"usage":{"input_tokens":12,"output_tokens":6}}"#,
    )?;
    assert!(oai.terminal.is_seen());
    assert!(!oai.out.is_interrupted());
    assert_eq!(oai.out.finish, Some(FinishKind::Stop));
    assert_eq!(oai.out.usage.web_searches, 1);

    let gem = run_plain(
        ProviderDialect::GoogleGemini,
        r#"{"id":"int_1","status":"completed","outputs":[{"type":"google_search_call","id":"gs_1"},{"type":"text","text":"done"}],"usage":{"input_tokens":8,"output_tokens":4}}"#,
    )?;
    assert!(gem.terminal.is_seen());
    assert!(!gem.out.is_interrupted());
    assert_eq!(gem.out.finish, Some(FinishKind::Stop));
    assert_eq!(gem.out.usage.web_searches, 1);
    assert_eq!(gem.out.provider_response_id.as_deref(), Some("int_1"));
    assert_eq!(gem.out.full_text, "done");
    Ok(())
}

#[test]
fn streaming_error_frame_redacts_provider_api_key() {
    let secret = ["AI", "zaSyTestSecretKey1234567890123456"].concat();
    let frame = crate::sse::SseFrame {
        id: None,
        event: Some("error".to_owned()),
        data: format!(
            r#"{{"error":{{"type":"authentication_error","message":"Rejected key {secret}"}}}}"#
        ),
    };
    let mut st = StreamState::default();
    st.handle_frame(
        ProviderDialect::GoogleGemini,
        &frame,
        &mut |_| {},
        &mut |_| {},
    );
    let reason = st.out.error_reason.as_deref().unwrap_or("");
    assert!(reason.contains("[REDACTED]"), "{reason}");
    assert!(!reason.contains(&secret), "{reason}");

    let raw_frame = crate::sse::SseFrame {
        id: None,
        event: Some("error".to_owned()),
        data: format!("invalid api key {secret}"),
    };
    let mut st_raw = StreamState::default();
    st_raw.handle_frame(
        ProviderDialect::GoogleGemini,
        &raw_frame,
        &mut |_| {},
        &mut |_| {},
    );
    let raw_reason = st_raw.out.error_reason.as_deref().unwrap_or("");
    assert!(raw_reason.contains("[REDACTED]"), "{raw_reason}");
    assert!(!raw_reason.contains(&secret), "{raw_reason}");
}

#[test]
fn gemini_media_only_eof_preserves_image_as_interrupted() -> Result<(), Box<dyn std::error::Error>>
{
    let mut st = StreamState::default();
    let chunk = r#"{"candidates":[{"content":{"parts":[{"inlineData":{"mimeType":"image/png","data":"iVBORw0KGgo="}}]}}]}"#;
    st.handle_payload(
        ProviderDialect::GoogleGemini,
        chunk,
        &mut |_| {},
        &mut |_| {},
    );
    assert!(st.has_media());
    crate::long_decode::finish_stream(ProviderDialect::GoogleGemini, &mut st)?;
    assert_eq!(st.out.media.len(), 1);
    assert!(st.out.is_interrupted());
    Ok(())
}

#[test]
fn gemini_step_delta_function_call_preserves_step_start_meta() {
    let mut st = StreamState::default();
    let frames = [
        r#"{"event_type":"step.start","index":0,"step":{"type":"function_call","id":"call_g1","name":"read","thought_signature":"sig_g1"}}"#,
        r#"{"event_type":"step.delta","index":0,"delta":{"type":"function_call","arguments":{"path":"src/lib.rs"}}}"#,
        r#"{"event_type":"interaction.requires_action","interaction":{"id":"int_2","status":"requires_action"}}"#,
    ];
    for f in frames {
        st.handle_payload(ProviderDialect::GoogleGemini, f, &mut |_| {}, &mut |_| {});
    }
    st.finalize(ProviderDialect::GoogleGemini);
    assert_eq!(st.out.tool_calls.len(), 1);
    assert_eq!(
        st.out.tool_calls.first().map(|c| (
            c.call_id.as_str(),
            c.name.as_str(),
            c.arguments_json.as_str(),
            c.thought_signature.as_deref(),
        )),
        Some((
            "call_g1",
            "read",
            r#"{"path":"src/lib.rs"}"#,
            Some("sig_g1"),
        ))
    );
}

#[test]
fn gemini_partial_args_array_paths_bounded() {
    use crate::providers::wire_decode_gemini::apply_gemini_partial_entry;
    use serde_json::json;

    let mut obj = serde_json::Map::new();
    apply_gemini_partial_entry(
        &mut obj,
        &json!({"jsonPath": "$.edits[0].path", "stringValue": "src/"}),
    );
    apply_gemini_partial_entry(
        &mut obj,
        &json!({"jsonPath": "$.edits[0].path", "stringValue": "lib.rs"}),
    );
    apply_gemini_partial_entry(
        &mut obj,
        &json!({"jsonPath": "$.edits[0].line", "numberValue": 7}),
    );
    apply_gemini_partial_entry(
        &mut obj,
        &json!({"jsonPath": "$.tags[1]", "stringValue": "ru"}),
    );
    apply_gemini_partial_entry(
        &mut obj,
        &json!({"jsonPath": "$.tags[1]", "stringValue": "st"}),
    );
    apply_gemini_partial_entry(
        &mut obj,
        &json!({"jsonPath": "$.matrix[0][1]", "boolValue": true}),
    );

    // Out-of-bounds and malformed paths are rejected safely without mutating the map.
    apply_gemini_partial_entry(
        &mut obj,
        &json!({"jsonPath": "$.edits[99999].path", "stringValue": "bad"}),
    );
    apply_gemini_partial_entry(
        &mut obj,
        &json!({"jsonPath": "$.edits[256].path", "stringValue": "bad"}),
    );
    apply_gemini_partial_entry(
        &mut obj,
        &json!({"jsonPath": "$.edits[abc].path", "stringValue": "bad"}),
    );
    apply_gemini_partial_entry(
        &mut obj,
        &json!({"jsonPath": "$.edits[0", "stringValue": "bad"}),
    );
    apply_gemini_partial_entry(
        &mut obj,
        &json!({"jsonPath": "$[0].root", "stringValue": "bad"}),
    );

    assert_eq!(
        Value::Object(obj),
        json!({
            "edits": [{"path": "src/lib.rs", "line": 7}],
            "tags": [null, "rust"],
            "matrix": [[null, true]]
        })
    );
}

#[test]
fn gemini_classic_partial_args_multi_chunk_string_and_will_continue_completion() {
    let mut st = StreamState::default();
    let frames = [
        r#"{"candidates":[{"content":{"parts":[{"thoughtSignature":"sig_p1","functionCall":{"id":"call_p1","name":"write_file","willContinue":true,"partialArgs":[{"jsonPath":"$.path","stringValue":"src/"},{"json_path":"$.content","string_value":"fn main() {\n"}]}}]}}]}"#,
        r#"{"candidates":[{"content":{"parts":[{"functionCall":{"willContinue":true,"partialArgs":[{"jsonPath":"$.path","stringValue":"main.rs"},{"jsonPath":"$.content","stringValue":"    println!(\"hi\");\n"}]}}]}}]}"#,
        r#"{"candidates":[{"content":{"parts":[{"functionCall":{"willContinue":true,"partialArgs":[{"jsonPath":"$.content","stringValue":"}\n"},{"jsonPath":"$.overwrite","boolValue":true},{"jsonPath":"$.mode","numberValue":644},{"jsonPath":"$.extra","nullValue":null}]}}]}}]}"#,
        r#"{"candidates":[{"content":{"parts":[{"functionCall":{"willContinue":false}}]},"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":10,"candidatesTokenCount":5}}"#,
    ];
    for f in frames {
        st.handle_payload(ProviderDialect::GoogleGemini, f, &mut |_| {}, &mut |_| {});
    }
    st.finalize(ProviderDialect::GoogleGemini);
    assert_eq!(st.out.tool_calls.len(), 1);
    let Some(call) = st.out.tool_calls.first() else {
        return;
    };
    assert_eq!(call.call_id, "call_p1");
    assert_eq!(call.name, "write_file");
    assert_eq!(call.thought_signature.as_deref(), Some("sig_p1"));
    let parsed: Value = serde_json::from_str(&call.arguments_json).unwrap_or(Value::Null);
    assert_eq!(
        parsed,
        serde_json::json!({
            "path": "src/main.rs",
            "content": "fn main() {\n    println!(\"hi\");\n}\n",
            "overwrite": true,
            "mode": 644,
            "extra": null
        })
    );
}

fn feed_tracked_frame(
    dialect: ProviderDialect,
    state: &mut StreamState,
    tracker: &mut crate::providers::idle_timeout::StreamIdleTracker,
    payload: &str,
) {
    let before = state.semantic_delta_count;
    state.handle_payload(dialect, payload, &mut |_| {}, &mut |_| {});
    tracker.observe_frame(state, before);
}

#[tokio::test(start_paused = true)]
async fn parallel_openai_server_tools_hold_phase_until_last_completes() {
    use crate::providers::idle_timeout::{IdlePhase, StreamIdleTracker};
    use bistre_protocol::ReasoningEffort;
    use std::time::Duration;
    use tokio::time::{Instant, advance};

    let mut state = StreamState::default();
    let mut tracker = StreamIdleTracker::for_effort(&ReasoningEffort::Medium, Instant::now());
    feed_tracked_frame(
        ProviderDialect::OpenAi,
        &mut state,
        &mut tracker,
        r#"{"type":"response.output_text.delta","delta":"Working..."}"#,
    );
    assert_eq!(tracker.phase(), IdlePhase::InVisibleText);

    feed_tracked_frame(
        ProviderDialect::OpenAi,
        &mut state,
        &mut tracker,
        r#"{"type":"response.output_item.added","output_index":0,"item":{"type":"web_search_call","id":"ws_1"}}"#,
    );
    feed_tracked_frame(
        ProviderDialect::OpenAi,
        &mut state,
        &mut tracker,
        r#"{"type":"response.output_item.added","output_index":1,"item":{"type":"code_interpreter_call","id":"ci_1"}}"#,
    );
    assert_eq!(tracker.phase(), IdlePhase::InServerTool);

    // First hosted tool completes while second is still running.
    feed_tracked_frame(
        ProviderDialect::OpenAi,
        &mut state,
        &mut tracker,
        r#"{"type":"response.output_item.done","output_index":0,"item":{"type":"web_search_call","id":"ws_1","status":"completed"}}"#,
    );
    advance(Duration::from_secs(300)).await;
    assert_eq!(tracker.phase(), IdlePhase::InServerTool);
    assert!(!tracker.is_expired(Instant::now()));

    // Second hosted tool completes and restores the 120s visible-text budget.
    feed_tracked_frame(
        ProviderDialect::OpenAi,
        &mut state,
        &mut tracker,
        r#"{"type":"response.output_item.done","output_index":1,"item":{"type":"code_interpreter_call","id":"ci_1","status":"completed"}}"#,
    );
    assert_eq!(tracker.phase(), IdlePhase::InVisibleText);
    advance(Duration::from_secs(119)).await;
    assert!(!tracker.is_expired(Instant::now()));
    advance(Duration::from_secs(1)).await;
    assert!(tracker.is_expired(Instant::now()));
}

#[tokio::test(start_paused = true)]
async fn parallel_anthropic_server_tools_hold_phase_until_last_completes() {
    use crate::providers::idle_timeout::{IdlePhase, StreamIdleTracker};
    use bistre_protocol::ReasoningEffort;
    use std::time::Duration;
    use tokio::time::{Instant, advance};

    let mut state = StreamState::default();
    let mut tracker = StreamIdleTracker::for_effort(&ReasoningEffort::Medium, Instant::now());
    feed_tracked_frame(
        ProviderDialect::Anthropic,
        &mut state,
        &mut tracker,
        r#"{"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}}"#,
    );
    feed_tracked_frame(
        ProviderDialect::Anthropic,
        &mut state,
        &mut tracker,
        r#"{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"plan"}}"#,
    );
    assert_eq!(tracker.phase(), IdlePhase::InThinking);

    for (idx, id, name) in [(1, "srv_1", "web_search"), (2, "srv_2", "code_execution")] {
        feed_tracked_frame(
            ProviderDialect::Anthropic,
            &mut state,
            &mut tracker,
            &format!(
                r#"{{"type":"content_block_start","index":{idx},"content_block":{{"type":"server_tool_use","id":"{id}","name":"{name}"}}}}"#
            ),
        );
        feed_tracked_frame(
            ProviderDialect::Anthropic,
            &mut state,
            &mut tracker,
            &format!(r#"{{"type":"content_block_stop","index":{idx}}}"#),
        );
    }
    assert_eq!(tracker.phase(), IdlePhase::InServerTool);

    // First result arrives; second hosted tool must keep InServerTool active.
    feed_tracked_frame(
        ProviderDialect::Anthropic,
        &mut state,
        &mut tracker,
        r#"{"type":"content_block_start","index":3,"content_block":{"type":"web_search_tool_result","tool_use_id":"srv_1","content":[]}}"#,
    );
    advance(Duration::from_secs(300)).await;
    assert_eq!(tracker.phase(), IdlePhase::InServerTool);
    assert!(!tracker.is_expired(Instant::now()));

    // Second result arrives and restores the 240s thinking budget.
    feed_tracked_frame(
        ProviderDialect::Anthropic,
        &mut state,
        &mut tracker,
        r#"{"type":"content_block_start","index":4,"content_block":{"type":"code_execution_tool_result","tool_use_id":"srv_2","content":[]}}"#,
    );
    assert_eq!(tracker.phase(), IdlePhase::InThinking);
    advance(Duration::from_secs(239)).await;
    assert!(!tracker.is_expired(Instant::now()));
    advance(Duration::from_secs(1)).await;
    assert!(tracker.is_expired(Instant::now()));
}

#[tokio::test(start_paused = true)]
async fn openai_additional_hosted_tools_enter_and_exit_server_tool_phase() {
    use crate::providers::idle_timeout::{IdlePhase, StreamIdleTracker};
    use bistre_protocol::ReasoningEffort;
    use std::time::Duration;
    use tokio::time::{Instant, advance};

    for (idx, tool_type) in [
        (0, "file_search_call"),
        (1, "image_generation_call"),
        (2, "mcp_call"),
    ] {
        let mut state = StreamState::default();
        let mut tracker = StreamIdleTracker::for_effort(&ReasoningEffort::Medium, Instant::now());
        feed_tracked_frame(
            ProviderDialect::OpenAi,
            &mut state,
            &mut tracker,
            r#"{"type":"response.output_text.delta","delta":"start"}"#,
        );
        let added = format!(
            r#"{{"type":"response.output_item.added","output_index":{idx},"item":{{"type":"{tool_type}","id":"item_{idx}"}}}}"#
        );
        let done = format!(
            r#"{{"type":"response.output_item.done","output_index":{idx},"item":{{"type":"{tool_type}","id":"item_{idx}","status":"completed"}}}}"#
        );
        // Duplicate start frames are idempotent.
        feed_tracked_frame(ProviderDialect::OpenAi, &mut state, &mut tracker, &added);
        feed_tracked_frame(ProviderDialect::OpenAi, &mut state, &mut tracker, &added);
        assert_eq!(tracker.phase(), IdlePhase::InServerTool, "{tool_type}");

        advance(Duration::from_secs(300)).await;
        assert!(!tracker.is_expired(Instant::now()), "{tool_type}");

        // Duplicate done frames are idempotent and restore prior phase.
        feed_tracked_frame(ProviderDialect::OpenAi, &mut state, &mut tracker, &done);
        feed_tracked_frame(ProviderDialect::OpenAi, &mut state, &mut tracker, &done);
        assert_eq!(tracker.phase(), IdlePhase::InVisibleText, "{tool_type}");
    }
}

#[tokio::test(start_paused = true)]
async fn anthropic_server_tool_use_enters_at_block_start_and_survives_input_delta_pause() {
    use crate::providers::idle_timeout::{IdlePhase, StreamIdleTracker};
    use bistre_protocol::ReasoningEffort;
    use std::time::Duration;
    use tokio::time::{Instant, advance};

    let mut state = StreamState::default();
    let mut tracker = StreamIdleTracker::for_effort(&ReasoningEffort::Medium, Instant::now());
    feed_tracked_frame(
        ProviderDialect::Anthropic,
        &mut state,
        &mut tracker,
        r#"{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"hi"}}"#,
    );
    assert_eq!(tracker.phase(), IdlePhase::InVisibleText);

    feed_tracked_frame(
        ProviderDialect::Anthropic,
        &mut state,
        &mut tracker,
        r#"{"type":"content_block_start","index":1,"content_block":{"type":"server_tool_use","id":"srv_big","name":"code_execution"}}"#,
    );
    assert_eq!(tracker.phase(), IdlePhase::InServerTool);

    feed_tracked_frame(
        ProviderDialect::Anthropic,
        &mut state,
        &mut tracker,
        r#"{"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{\"code\":\"print(1)\"}"}}"#,
    );
    advance(Duration::from_secs(300)).await;
    assert_eq!(tracker.phase(), IdlePhase::InServerTool);
    assert!(!tracker.is_expired(Instant::now()));

    feed_tracked_frame(
        ProviderDialect::Anthropic,
        &mut state,
        &mut tracker,
        r#"{"type":"content_block_stop","index":1}"#,
    );
    assert_eq!(tracker.phase(), IdlePhase::InServerTool);

    feed_tracked_frame(
        ProviderDialect::Anthropic,
        &mut state,
        &mut tracker,
        r#"{"type":"content_block_start","index":2,"content_block":{"type":"code_execution_tool_result","tool_use_id":"srv_big","content":[]}}"#,
    );
    assert_eq!(tracker.phase(), IdlePhase::InVisibleText);
}

#[tokio::test(start_paused = true)]
async fn gemini_hosted_tools_survive_arguments_delta_and_step_stop() {
    use crate::providers::idle_timeout::{IdlePhase, StreamIdleTracker};
    use bistre_protocol::ReasoningEffort;
    use std::time::Duration;
    use tokio::time::{Instant, advance};

    for (call_type, result_type, id) in [
        ("google_search_call", "google_search_result", "gs_1"),
        ("url_context_call", "url_context_result", "uc_1"),
        ("code_execution_call", "code_execution_result", "ce_1"),
    ] {
        let mut state = StreamState::default();
        let mut tracker = StreamIdleTracker::for_effort(&ReasoningEffort::Medium, Instant::now());
        feed_tracked_frame(
            ProviderDialect::GoogleGemini,
            &mut state,
            &mut tracker,
            r#"{"event_type":"step.delta","index":0,"delta":{"type":"text","text":"checking"}}"#,
        );
        assert_eq!(tracker.phase(), IdlePhase::InVisibleText);

        feed_tracked_frame(
            ProviderDialect::GoogleGemini,
            &mut state,
            &mut tracker,
            &format!(
                r#"{{"event_type":"step.start","index":1,"step":{{"type":"{call_type}","id":"{id}"}}}}"#
            ),
        );
        feed_tracked_frame(
            ProviderDialect::GoogleGemini,
            &mut state,
            &mut tracker,
            r#"{"event_type":"step.delta","index":1,"delta":{"type":"arguments_delta","arguments":"{\"q\":\"rust\"}"}}"#,
        );
        feed_tracked_frame(
            ProviderDialect::GoogleGemini,
            &mut state,
            &mut tracker,
            r#"{"event_type":"step.stop","index":1}"#,
        );
        advance(Duration::from_secs(300)).await;
        assert_eq!(tracker.phase(), IdlePhase::InServerTool, "{call_type}");
        assert!(!tracker.is_expired(Instant::now()), "{call_type}");
        assert!(!state.out.dropped_incomplete_tool_calls, "{call_type}");

        feed_tracked_frame(
            ProviderDialect::GoogleGemini,
            &mut state,
            &mut tracker,
            &format!(
                r#"{{"event_type":"step.start","index":2,"step":{{"type":"{result_type}","call_id":"{id}"}}}}"#
            ),
        );
        assert_eq!(tracker.phase(), IdlePhase::InVisibleText, "{call_type}");
    }
}

#[tokio::test(start_paused = true)]
async fn gemini_hosted_tool_exits_on_subsequent_model_text_thought_or_client_tool() {
    use crate::providers::idle_timeout::{IdlePhase, StreamIdleTracker};
    use bistre_protocol::ReasoningEffort;
    use tokio::time::Instant;

    let exits = [
        (
            r#"{"event_type":"step.delta","index":2,"delta":{"type":"text","text":"done"}}"#,
            IdlePhase::InVisibleText,
        ),
        (
            r#"{"event_type":"step.delta","index":2,"delta":{"type":"thought_summary","content":{"type":"text","text":"next"}}}"#,
            IdlePhase::InThinking,
        ),
        (
            r#"{"event_type":"step.start","index":2,"step":{"type":"function_call","id":"fc_1","name":"read","arguments":{}}}"#,
            IdlePhase::AwaitingFirstDelta,
        ),
    ];
    for (exit_frame, expected_phase) in exits {
        let mut state = StreamState::default();
        let mut tracker = StreamIdleTracker::for_effort(&ReasoningEffort::Medium, Instant::now());
        feed_tracked_frame(
            ProviderDialect::GoogleGemini,
            &mut state,
            &mut tracker,
            r#"{"event_type":"step.start","index":1,"step":{"type":"google_search","id":"gs_2"}}"#,
        );
        assert_eq!(tracker.phase(), IdlePhase::InServerTool);
        feed_tracked_frame(
            ProviderDialect::GoogleGemini,
            &mut state,
            &mut tracker,
            exit_frame,
        );
        assert!(!state.has_active_server_tools());
        assert_eq!(tracker.phase(), expected_phase);
    }
}

#[test]
fn server_tool_ledger_structural_guard() {
    let forbidden = concat!("server_tool", "_active");
    let sources = [
        ("wire_stream/mod.rs", include_str!("wire_stream/mod.rs")),
        (
            "wire_stream/dispatch.rs",
            include_str!("wire_stream/dispatch.rs"),
        ),
        (
            "wire_stream/outcome.rs",
            include_str!("wire_stream/outcome.rs"),
        ),
        (
            "wire_stream/finalize.rs",
            include_str!("wire_stream/finalize.rs"),
        ),
        (
            "wire_stream/tool_args.rs",
            include_str!("wire_stream/tool_args.rs"),
        ),
        (
            "wire_decode_openai/mod.rs",
            include_str!("wire_decode_openai/mod.rs"),
        ),
        (
            "wire_decode_openai/outputs.rs",
            include_str!("wire_decode_openai/outputs.rs"),
        ),
        (
            "wire_decode_openai/chat.rs",
            include_str!("wire_decode_openai/chat.rs"),
        ),
        (
            "wire_decode_anthropic/mod.rs",
            include_str!("wire_decode_anthropic/mod.rs"),
        ),
        (
            "wire_decode_anthropic/wire.rs",
            include_str!("wire_decode_anthropic/wire.rs"),
        ),
        (
            "wire_decode_anthropic/blocks.rs",
            include_str!("wire_decode_anthropic/blocks.rs"),
        ),
        (
            "wire_decode_gemini/mod.rs",
            include_str!("wire_decode_gemini/mod.rs"),
        ),
        (
            "wire_decode_gemini/partial_args.rs",
            include_str!("wire_decode_gemini/partial_args.rs"),
        ),
        (
            "wire_decode_gemini/interactions.rs",
            include_str!("wire_decode_gemini/interactions.rs"),
        ),
        (
            "wire_decode_gemini/items.rs",
            include_str!("wire_decode_gemini/items.rs"),
        ),
        (
            "wire_decode_gemini/classic.rs",
            include_str!("wire_decode_gemini/classic.rs"),
        ),
        ("wire_parse/mod.rs", include_str!("wire_parse/mod.rs")),
        ("wire_parse/models.rs", include_str!("wire_parse/models.rs")),
        ("wire_parse/usage.rs", include_str!("wire_parse/usage.rs")),
        ("idle_timeout.rs", include_str!("idle_timeout.rs")),
    ];
    for (name, src) in sources {
        assert!(
            !src.contains(forbidden),
            "{name} must not reintroduce boolean {forbidden}"
        );
    }
    let expected = [
        "web_search_call",
        "code_interpreter_call",
        "file_search_call",
        "image_generation_call",
        "mcp_call",
    ];
    assert_eq!(OPENAI_HOSTED_TOOL_TYPES, expected);
    for (idx, tool_type) in expected.iter().enumerate() {
        assert!(is_openai_hosted_tool_type(tool_type), "{tool_type}");
        let mut st = StreamState::default();
        let added = format!(
            r#"{{"type":"response.output_item.added","output_index":{idx},"item":{{"type":"{tool_type}","id":"id_{idx}"}}}}"#
        );
        let done = format!(
            r#"{{"type":"response.output_item.done","output_index":{idx},"item":{{"type":"{tool_type}","id":"id_{idx}"}}}}"#
        );
        st.handle_payload(ProviderDialect::OpenAi, &added, &mut |_| {}, &mut |_| {});
        assert!(
            st.has_active_server_tools(),
            "{tool_type} must enter ledger"
        );
        st.handle_payload(ProviderDialect::OpenAi, &done, &mut |_| {}, &mut |_| {});
        assert!(
            !st.has_active_server_tools(),
            "{tool_type} must exit ledger"
        );
    }
}

#[test]
fn can_safely_retry_latches_monotonically_across_dialects() {
    let clean = StreamState::default();
    assert!(clean.can_safely_retry());

    for (idx, tool_type) in OPENAI_HOSTED_TOOL_TYPES.iter().enumerate() {
        let mut st = StreamState::default();
        let added = format!(
            r#"{{"type":"response.output_item.added","output_index":{idx},"item":{{"type":"{tool_type}","id":"id_{idx}"}}}}"#
        );
        let done = format!(
            r#"{{"type":"response.output_item.done","output_index":{idx},"item":{{"type":"{tool_type}","id":"id_{idx}"}}}}"#
        );
        st.handle_payload(ProviderDialect::OpenAi, &added, &mut |_| {}, &mut |_| {});
        assert!(
            !st.can_safely_retry(),
            "{tool_type} active must block retry"
        );
        st.handle_payload(ProviderDialect::OpenAi, &done, &mut |_| {}, &mut |_| {});
        st.finalize(ProviderDialect::OpenAi);
        assert!(
            !st.can_safely_retry(),
            "{tool_type} must stay latched after exit and finalize"
        );
    }

    let mut anth = StreamState::default();
    anth.handle_payload(
        ProviderDialect::Anthropic,
        r#"{"type":"content_block_start","index":0,"content_block":{"type":"server_tool_use","id":"srv_1","name":"web_search"}}"#,
        &mut |_| {},
        &mut |_| {},
    );
    anth.handle_payload(
        ProviderDialect::Anthropic,
        r#"{"type":"content_block_start","index":1,"content_block":{"type":"web_search_tool_result","tool_use_id":"srv_1","content":[]}}"#,
        &mut |_| {},
        &mut |_| {},
    );
    anth.finalize(ProviderDialect::Anthropic);
    assert!(!anth.can_safely_retry());

    let mut gem_code = StreamState::default();
    gem_code.handle_payload(
        ProviderDialect::GoogleGemini,
        r#"{"candidates":[{"content":{"parts":[{"executableCode":{"language":"PYTHON","code":"print(1)"}}]}}]}"#,
        &mut |_| {},
        &mut |_| {},
    );
    assert!(!gem_code.can_safely_retry());

    let mut billed = StreamState::default();
    billed.out.usage.web_searches = 1;
    assert!(!billed.can_safely_retry());

    let mut paused = StreamState::default();
    paused.out.server_tool_pause_ms = 5;
    assert!(!paused.can_safely_retry());
}

#[test]
fn finish_stream_blocks_retry_after_server_tool_but_retries_clean_stream()
-> Result<(), Box<dyn std::error::Error>> {
    let mut clean_eof = StreamState::default();
    let eof_err = crate::long_decode::finish_stream(ProviderDialect::OpenAi, &mut clean_eof)
        .err()
        .ok_or("clean premature EOF must stay retryable")?;
    assert_eq!(eof_err.key, DiagnosticKey::ProviderStreamInterrupted);
    assert!(crate::turn_context::is_auto_retryable(&eof_err));

    let mut mcp_eof = StreamState::default();
    mcp_eof.handle_payload(
        ProviderDialect::OpenAi,
        r#"{"type":"response.output_item.added","output_index":0,"item":{"type":"mcp_call","id":"mcp_1"}}"#,
        &mut |_| {},
        &mut |_| {},
    );
    mcp_eof.handle_payload(
        ProviderDialect::OpenAi,
        r#"{"type":"response.output_item.done","output_index":0,"item":{"type":"mcp_call","id":"mcp_1"}}"#,
        &mut |_| {},
        &mut |_| {},
    );
    crate::long_decode::finish_stream(ProviderDialect::OpenAi, &mut mcp_eof)?;
    assert!(mcp_eof.out.is_interrupted());

    let mut anth_err = StreamState::default();
    anth_err.handle_payload(
        ProviderDialect::Anthropic,
        r#"{"type":"message_delta","usage":{"server_tool_use":{"web_search_requests":1}}}"#,
        &mut |_| {},
        &mut |_| {},
    );
    anth_err.handle_payload(
        ProviderDialect::Anthropic,
        r#"{"type":"error","error":{"type":"overloaded_error","message":"busy"}}"#,
        &mut |_| {},
        &mut |_| {},
    );
    crate::long_decode::finish_stream(ProviderDialect::Anthropic, &mut anth_err)?;
    assert!(anth_err.out.is_interrupted());
    Ok(())
}

#[test]
fn single_stream_retry_predicate_structural_guard() {
    let sources = [
        ("transport.rs", include_str!("client/transport.rs")),
        ("error_policy/mod.rs", include_str!("error_policy/mod.rs")),
        (
            "error_policy/classify.rs",
            include_str!("error_policy/classify.rs"),
        ),
        (
            "error_policy/heals.rs",
            include_str!("error_policy/heals.rs"),
        ),
        (
            "error_policy/mutate.rs",
            include_str!("error_policy/mutate.rs"),
        ),
        ("long_decode.rs", include_str!("../context/long_decode.rs")),
        (
            "wire_replay.rs",
            include_str!("../engine/run_machine/wire_replay.rs"),
        ),
    ];
    for (name, src) in sources {
        assert!(
            !src.contains("may_retry_stream"),
            "{name} must not define/call may_retry_stream"
        );
        assert!(
            !src.contains("can_retry_stream"),
            "{name} must not define/call can_retry_stream"
        );
    }
    assert!(include_str!("client/transport.rs").contains("state.can_safely_retry()"));
    assert!(include_str!("../context/long_decode.rs").contains("state.can_safely_retry()"));
    assert!(
        include_str!("../engine/run_machine/wire_replay.rs").contains("state.can_safely_retry()")
    );
}

#[test]
fn incremental_tool_call_id_set_handles_parallel_collisions_replay_and_xml_heal() {
    let mut st = StreamState::default();
    st.push_tool_call_ex("call_1", "read".to_owned(), "{}".to_owned(), None, false);
    // Colliding raw ID on a distinct parallel slot synthesizes a unique suffix.
    st.push_tool_call_ex("call_1", "grep".to_owned(), "{}".to_owned(), None, false);
    // Summary replay of an already-seen raw ID is deduplicated.
    st.push_tool_call_ex("call_1", "read".to_owned(), "{}".to_owned(), None, true);
    // Distinct raw IDs that sanitize to the same identifier stay distinct.
    st.push_tool_call_ex("call.a", "read".to_owned(), "{}".to_owned(), None, false);
    st.push_tool_call_ex("call:a", "grep".to_owned(), "{}".to_owned(), None, false);
    // Empty raw ID colliding with an existing synthesized call_<ordinal> gets suffixed.
    st.push_tool_call_ex("call_5", "glob".to_owned(), "{}".to_owned(), None, false);
    st.push_tool_call_ex("", "shell".to_owned(), "{}".to_owned(), None, false);
    st.finalize(ProviderDialect::OpenAi);

    let ids: Vec<&str> = st
        .out
        .tool_calls
        .iter()
        .map(|c| c.call_id.as_str())
        .collect();
    assert_eq!(
        ids,
        [
            "call_1", "call_1_2", "calla", "calla_2", "call_5", "call_5_2"
        ]
    );
    assert_eq!(st.sanitized_tool_call_ids.len(), ids.len());
    for id in &ids {
        assert!(st.sanitized_tool_call_ids.contains(*id), "missing {id}");
    }

    // Empty raw ID at ordinal 1 collides with an earlier explicit "call_1".
    let mut collide = StreamState::default();
    collide.push_tool_call_ex("call_1", "read".to_owned(), "{}".to_owned(), None, false);
    collide.push_tool_call_ex("", "grep".to_owned(), "{}".to_owned(), None, false);
    let collide_ids: Vec<&str> = collide
        .out
        .tool_calls
        .iter()
        .map(|c| c.call_id.as_str())
        .collect();
    assert_eq!(collide_ids, ["call_1", "call_1_2"]);
    assert!(collide.sanitized_tool_call_ids.contains("call_1_2"));

    // XML-healed CustomOpenAi tool calls also sync sanitized_tool_call_ids in finalize.
    let mut healed = StreamState::default();
    healed.out.full_text =
        "<tool_call>{\"name\":\"read\",\"arguments\":{\"path\":\"a.rs\"}}</tool_call>".to_owned();
    healed.finalize(ProviderDialect::CustomOpenAi);
    assert_eq!(healed.out.tool_calls.len(), 1);
    let healed_id = healed
        .out
        .tool_calls
        .first()
        .map_or("", |c| c.call_id.as_str());
    assert_ne!(healed_id, "");
    assert!(healed.sanitized_tool_call_ids.contains(healed_id));
}

#[test]
fn anthropic_sse_all_block_variants_and_server_tool_use_suppression() {
    let mut st = StreamState::default();
    let frames = [
        r#"{"type":"message_start","message":{"id":"msg_enum_1"}}"#,
        r#"{"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":"step 1; "}}"#,
        r#"{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"step 2"}}"#,
        r#"{"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"sig_abc"}}"#,
        r#"{"type":"content_block_stop","index":0}"#,
        r#"{"type":"content_block_start","index":1,"content_block":{"type":"redacted_thinking","data":"red_blob"}}"#,
        r#"{"type":"content_block_stop","index":1}"#,
        r#"{"type":"content_block_start","index":2,"content_block":{"type":"compaction","content":"sum A; "}}"#,
        r#"{"type":"content_block_delta","index":2,"delta":{"type":"compaction_delta","content":"sum B"}}"#,
        r#"{"type":"content_block_stop","index":2}"#,
        r#"{"type":"content_block_start","index":3,"content_block":{"type":"server_tool_use","id":"srv_1","name":"web_search"}}"#,
        r#"{"type":"content_block_delta","index":3,"delta":{"type":"input_json_delta","partial_json":"{\"q\":\"rust\"}"}}"#,
        r#"{"type":"content_block_stop","index":3}"#,
        r#"{"type":"content_block_start","index":4,"content_block":{"type":"mcp_tool_use","id":"mcp_1","name":"docs"}}"#,
        r#"{"type":"content_block_delta","index":4,"delta":{"type":"input_json_delta","partial_json":"{\"k\":\"v\"}"}}"#,
        r#"{"type":"content_block_stop","index":4}"#,
    ];
    for f in frames {
        st.handle_payload(ProviderDialect::Anthropic, f, &mut |_| {}, &mut |_| {});
    }
    assert_eq!(st.visible_chunks, 0);
    assert_eq!(st.out.tool_calls, Vec::new());

    let tool_frames = [
        r#"{"type":"content_block_start","index":5,"content_block":{"type":"tool_use","id":"toolu_9","name":"read"}}"#,
        r#"{"type":"content_block_delta","index":5,"delta":{"type":"input_json_delta","partial_json":"{\"path\":\"lib.rs\"}"}}"#,
        r#"{"type":"content_block_stop","index":5}"#,
        r#"{"type":"message_delta","delta":{"stop_reason":"tool_use"}}"#,
        r#"{"type":"message_stop"}"#,
    ];
    for f in tool_frames {
        st.handle_payload(ProviderDialect::Anthropic, f, &mut |_| {}, &mut |_| {});
    }
    st.finalize(ProviderDialect::Anthropic);

    assert_eq!(st.visible_chunks, 1);
    assert_eq!(
        st.out.reasoning_blocks,
        [
            ReasoningBlock::AnthropicThinking {
                thinking: "step 1; step 2".to_owned(),
                signature: "sig_abc".to_owned(),
            },
            ReasoningBlock::AnthropicRedactedThinking {
                data: "red_blob".to_owned(),
            },
            ReasoningBlock::AnthropicCompaction {
                content: "sum A; sum B".to_owned(),
            },
        ]
    );
    assert_eq!(st.out.tool_calls.len(), 1);
    assert_eq!(
        st.out.tool_calls.first().map(|c| (
            c.call_id.as_str(),
            c.name.as_str(),
            c.arguments_json.as_str()
        )),
        Some(("toolu_9", "read", r#"{"path":"lib.rs"}"#))
    );
}

#[test]
fn anthropic_sse_deltas_without_block_start_accumulate_cleanly() {
    let mut st = StreamState::default();
    st.handle_payload(
        ProviderDialect::Anthropic,
        r#"{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"fast thought"}}"#,
        &mut |_| {},
        &mut |_| {},
    );
    st.handle_payload(
        ProviderDialect::Anthropic,
        r#"{"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"sig_fast"}}"#,
        &mut |_| {},
        &mut |_| {},
    );
    st.handle_payload(
        ProviderDialect::Anthropic,
        r#"{"type":"content_block_stop","index":0}"#,
        &mut |_| {},
        &mut |_| {},
    );
    st.handle_payload_without_fast_path(
        ProviderDialect::Anthropic,
        r#"{"type":"content_block_delta","index":1,"delta":{"type":"thinking_delta","thinking":"slow thought"}}"#,
        &mut |_| {},
        &mut |_| {},
    );
    st.handle_payload(
        ProviderDialect::Anthropic,
        r#"{"type":"content_block_delta","index":1,"delta":{"type":"signature_delta","signature":"sig_slow"}}"#,
        &mut |_| {},
        &mut |_| {},
    );
    st.handle_payload(
        ProviderDialect::Anthropic,
        r#"{"type":"content_block_stop","index":1}"#,
        &mut |_| {},
        &mut |_| {},
    );
    st.handle_payload(
        ProviderDialect::Anthropic,
        r#"{"type":"content_block_delta","index":2,"delta":{"type":"compaction_delta","content":"compact note"}}"#,
        &mut |_| {},
        &mut |_| {},
    );
    st.handle_payload(
        ProviderDialect::Anthropic,
        r#"{"type":"content_block_stop","index":2}"#,
        &mut |_| {},
        &mut |_| {},
    );
    st.handle_payload(
        ProviderDialect::Anthropic,
        r#"{"type":"content_block_delta","index":3,"delta":{"type":"input_json_delta","partial_json":"{\"a\":1}"}}"#,
        &mut |_| {},
        &mut |_| {},
    );
    st.handle_payload(
        ProviderDialect::Anthropic,
        r#"{"type":"content_block_stop","index":3}"#,
        &mut |_| {},
        &mut |_| {},
    );
    st.finalize(ProviderDialect::Anthropic);

    assert_eq!(st.visible_chunks, 1);
    assert_eq!(st.out.tool_calls, Vec::new());
    assert_eq!(
        st.out.reasoning_blocks,
        [
            ReasoningBlock::AnthropicThinking {
                thinking: "fast thought".to_owned(),
                signature: "sig_fast".to_owned(),
            },
            ReasoningBlock::AnthropicThinking {
                thinking: "slow thought".to_owned(),
                signature: "sig_slow".to_owned(),
            },
            ReasoningBlock::AnthropicCompaction {
                content: "compact note".to_owned(),
            },
        ]
    );
}

#[test]
fn anthropic_plain_json_all_block_variants_and_server_tool_use() {
    let mut st = StreamState::default();
    let plain = r#"{
        "id": "msg_plain_1",
        "type": "message",
        "stop_reason": "tool_use",
        "content": [
            {"type": "thinking", "thinking": "plain thought", "signature": "sig_plain"},
            {"type": "redacted_thinking", "data": "red_plain"},
            {"type": "compaction", "content": "compacted summary"},
            {"type": "server_tool_use", "id": "srv_plain", "name": "web_search", "input": {"q": "x"}},
            {"type": "web_search_tool_result", "tool_use_id": "srv_plain", "content": []},
            {"type": "tool_use", "id": "toolu_plain", "name": "grep", "input": {"pattern": "enum"}},
            {"type": "text", "text": "Done."}
        ]
    }"#;
    st.handle_payload(ProviderDialect::Anthropic, plain, &mut |_| {}, &mut |_| {});
    st.finalize(ProviderDialect::Anthropic);

    assert!(st.out.is_plain_json());
    assert!(st.server_tool_observed);
    assert_eq!(st.out.full_text, "Done.");
    assert_eq!(st.out.thinking_text, "plain thought");
    assert_eq!(
        st.out.reasoning_blocks,
        [
            ReasoningBlock::AnthropicThinking {
                thinking: "plain thought".to_owned(),
                signature: "sig_plain".to_owned(),
            },
            ReasoningBlock::AnthropicRedactedThinking {
                data: "red_plain".to_owned(),
            },
            ReasoningBlock::AnthropicCompaction {
                content: "compacted summary".to_owned(),
            },
        ]
    );
    assert_eq!(st.out.tool_calls.len(), 1);
    assert_eq!(
        st.out.tool_calls.first().map(|c| (
            c.call_id.as_str(),
            c.name.as_str(),
            c.arguments_json.as_str()
        )),
        Some(("toolu_plain", "grep", r#"{"pattern": "enum"}"#))
    );
}

#[test]
fn gemini_event_id_ring_window_evicts_oldest_and_deduplicates_latest_8192() {
    let mut st = StreamState::for_dialect(ProviderDialect::GoogleGemini);
    for idx in 0..8_192 {
        assert!(!st.record_gemini_event_id(&format!("ev_{idx}")));
    }
    assert_eq!(
        st.dialect.gemini().map(|acc| acc.seen_event_ids.len()),
        Some(8_192)
    );
    // Duplicate inside the active 8192-entry window is rejected.
    assert!(st.record_gemini_event_id("ev_0"));
    assert!(st.record_gemini_event_id("ev_8191"));

    // Inserting the 8193rd unique ID evicts the oldest (ev_0) while keeping ev_1..=ev_8192.
    assert!(!st.record_gemini_event_id("ev_8192"));
    assert_eq!(
        st.dialect.gemini().map(|acc| acc.seen_event_ids.len()),
        Some(8_192)
    );
    assert!(st.record_gemini_event_id("ev_1"));
    assert!(st.record_gemini_event_id("ev_8191"));
    assert!(st.record_gemini_event_id("ev_8192"));
    // Evicted oldest ID is no longer considered a duplicate.
    assert!(!st.record_gemini_event_id("ev_0"));
}

#[test]
fn anthropic_truncated_tool_only_stream_marks_interrupted_and_drops_incomplete_tool() {
    let mut st = StreamState::for_dialect(ProviderDialect::Anthropic);
    let frames = [
        r#"{"type":"message_start","message":{"id":"msg_trunc_1"}}"#,
        r#"{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"toolu_trunc","name":"read"}}"#,
        r#"{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{\"path\":\"src/"}}"#,
        r#"{"type":"message_stop"}"#,
    ];
    for f in frames {
        st.handle_payload(ProviderDialect::Anthropic, f, &mut |_| {}, &mut |_| {});
    }
    st.finalize(ProviderDialect::Anthropic);

    assert!(st.out.is_interrupted());
    assert!(st.out.dropped_incomplete_tool_calls);
    assert_eq!(st.out.tool_calls, Vec::new());
}

#[test]
fn cancelled_streams_flush_signed_reasoning_and_drop_unclosed_tool_calls_across_dialects() {
    let mut anth = StreamState::for_dialect(ProviderDialect::Anthropic);
    for f in [
        r#"{"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":"plan"}}"#,
        r#"{"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"sig_cancel"}}"#,
        r#"{"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"toolu_c","name":"shell"}}"#,
        r#"{"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{\"cmd\":\"ls"}}"#,
    ] {
        anth.handle_payload(ProviderDialect::Anthropic, f, &mut |_| {}, &mut |_| {});
    }
    anth.out.disposition = StreamDisposition::Cancelled;
    anth.finalize(ProviderDialect::Anthropic);
    assert!(anth.out.is_cancelled());
    assert!(anth.out.dropped_incomplete_tool_calls);
    assert_eq!(anth.out.tool_calls, Vec::new());
    assert_eq!(
        anth.out.reasoning_blocks,
        [ReasoningBlock::AnthropicThinking {
            thinking: "plan".to_owned(),
            signature: "sig_cancel".to_owned(),
        }]
    );

    let mut gem = StreamState::for_dialect(ProviderDialect::GoogleGemini);
    for f in [
        r#"{"event_type":"step.delta","index":0,"delta":{"type":"thought_summary","content":{"type":"text","text":"thinking"}}}"#,
        r#"{"event_type":"step.delta","index":0,"delta":{"type":"thought_signature","signature":"gsig_c"}}"#,
        r#"{"event_type":"step.start","index":1,"step":{"type":"function_call","id":"fc_c","name":"read"}}"#,
        r#"{"event_type":"step.delta","index":1,"delta":{"type":"arguments_delta","arguments":"{\"path\":\"a"}}"#,
    ] {
        gem.handle_payload(ProviderDialect::GoogleGemini, f, &mut |_| {}, &mut |_| {});
    }
    gem.out.disposition = StreamDisposition::Cancelled;
    gem.finalize(ProviderDialect::GoogleGemini);
    assert!(gem.out.is_cancelled());
    assert!(gem.out.dropped_incomplete_tool_calls);
    assert_eq!(gem.out.tool_calls, Vec::new());
    assert_eq!(
        gem.out.reasoning_blocks,
        [ReasoningBlock::GeminiThought {
            text: "thinking".to_owned(),
            signature: Some("gsig_c".to_owned()),
        }]
    );

    let mut oai = StreamState::for_dialect(ProviderDialect::OpenAi);
    for f in [
        r#"{"type":"response.output_item.added","output_index":0,"item":{"type":"function_call","call_id":"call_c","name":"read"}}"#,
        r#"{"type":"response.function_call_arguments.delta","output_index":0,"delta":"{\"path\":\"b"}"#,
    ] {
        oai.handle_payload(ProviderDialect::OpenAi, f, &mut |_| {}, &mut |_| {});
    }
    oai.out.disposition = StreamDisposition::Cancelled;
    oai.finalize(ProviderDialect::OpenAi);
    assert!(oai.out.is_cancelled());
    assert!(oai.out.dropped_incomplete_tool_calls);
    assert_eq!(oai.out.tool_calls, Vec::new());
}

#[test]
fn gemini_preserves_camelcase_thought_signature_and_function_call_signature() {
    let mut summary = StreamState::for_dialect(ProviderDialect::GoogleGemini);
    let plain = r#"{
        "id": "int_camel",
        "status": "requires_action",
        "outputs": [
            {"type": "thought", "summary": [{"type": "text", "text": "camel summary"}], "thoughtSignature": "sig_camel"},
            {"type": "function_call", "id": "fc_sig", "name": "read", "arguments": {"path": "a.rs"}, "signature": "sig_fc"}
        ]
    }"#;
    summary.handle_payload(
        ProviderDialect::GoogleGemini,
        plain,
        &mut |_| {},
        &mut |_| {},
    );
    summary.finalize(ProviderDialect::GoogleGemini);
    assert_eq!(
        summary.out.reasoning_blocks,
        [ReasoningBlock::GeminiThought {
            text: "camel summary".to_owned(),
            signature: Some("sig_camel".to_owned()),
        }]
    );
    assert_eq!(
        summary
            .out
            .tool_calls
            .first()
            .and_then(|c| c.thought_signature.as_deref()),
        Some("sig_fc")
    );

    let mut streamed = StreamState::for_dialect(ProviderDialect::GoogleGemini);
    for f in [
        r#"{"event_type":"step.start","index":0,"step":{"type":"function_call","id":"fc_delta","name":"grep"}}"#,
        r#"{"event_type":"step.delta","index":0,"delta":{"type":"function_call","signature":"sig_delta","arguments":{"pattern":"x"}}}"#,
        r#"{"event_type":"interaction.requires_action","interaction":{"id":"int_delta","status":"requires_action"}}"#,
    ] {
        streamed.handle_payload(ProviderDialect::GoogleGemini, f, &mut |_| {}, &mut |_| {});
    }
    streamed.finalize(ProviderDialect::GoogleGemini);
    assert_eq!(
        streamed
            .out
            .tool_calls
            .first()
            .and_then(|c| c.thought_signature.as_deref()),
        Some("sig_delta")
    );
}

#[test]
fn gemini_media_output_tokens_case_insensitive_and_preserved_across_trailing_text_usage() {
    let mut st = StreamState::for_dialect(ProviderDialect::GoogleGemini);
    let media_chunk = r#"{
        "candidates": [{"content": {"parts": [{"text": "img"}]}}],
        "usageMetadata": {
            "promptTokenCount": 10,
            "candidatesTokenCount": 165,
            "candidatesTokensDetails": [
                {"modality": "image", "tokenCount": 120},
                {"modality": "Audio", "tokenCount": 45}
            ]
        }
    }"#;
    let trailing_text_usage = r#"{
        "candidates": [{"content": {"parts": [{"text": " done"}]}, "finishReason": "STOP"}],
        "usageMetadata": {
            "promptTokenCount": 10,
            "candidatesTokenCount": 195,
            "candidatesTokensDetails": [
                {"modality": "TEXT", "tokenCount": 30}
            ]
        }
    }"#;
    st.handle_payload(
        ProviderDialect::GoogleGemini,
        media_chunk,
        &mut |_| {},
        &mut |_| {},
    );
    st.handle_payload(
        ProviderDialect::GoogleGemini,
        trailing_text_usage,
        &mut |_| {},
        &mut |_| {},
    );
    st.finalize(ProviderDialect::GoogleGemini);
    assert_eq!(st.out.usage.output_image_tokens, 120);
    assert_eq!(st.out.usage.output_audio_tokens, 45);
    assert_eq!(st.out.usage.output_tokens, 195);
}

#[test]
fn malformed_sse_frames_and_terminal_failures_clear_server_tools_cleanly()
-> Result<(), Box<dyn std::error::Error>> {
    let mut framer = crate::sse::SseFramer::default();
    let mut out_frames = Vec::new();
    // Split UTF-8 BOM across chunks, followed by non-JSON error frame and truncated EOF frame.
    out_frames.extend(framer.push_frames(&[0xEF, 0xBB])?);
    out_frames.extend(framer.push_frames(&[0xBF])?);
    out_frames.extend(framer.push_frames(b"event: error\ndata: upstream gateway timeout\n\n")?);
    out_frames.extend(
        framer.push_frames(b"data: {\"type\":\"content_block_delta\",\ndata: \"index\":0}")?,
    );
    out_frames.extend(framer.finish_frames());
    assert_eq!(out_frames.len(), 2);

    let mut err_state = StreamState::for_dialect(ProviderDialect::Anthropic);
    if let Some(err_frame) = out_frames.first() {
        err_state.handle_frame(
            ProviderDialect::Anthropic,
            err_frame,
            &mut |_| {},
            &mut |_| {},
        );
    }
    assert_eq!(
        err_state.out.error_reason.as_deref(),
        Some("upstream gateway timeout")
    );

    // OpenAI response.failed and Gemini interaction.failed must clear active server tools.
    let mut oai = StreamState::for_dialect(ProviderDialect::OpenAi);
    oai.handle_payload(
        ProviderDialect::OpenAi,
        r#"{"type":"response.output_item.added","output_index":0,"item":{"type":"web_search_call","id":"ws_f"}}"#,
        &mut |_| {},
        &mut |_| {},
    );
    assert!(oai.has_active_server_tools());
    oai.handle_payload(
        ProviderDialect::OpenAi,
        r#"{"type":"response.failed","response":{"id":"resp_f","status":"failed","error":{"message":"boom"}}}"#,
        &mut |_| {},
        &mut |_| {},
    );
    assert!(!oai.has_active_server_tools());

    let mut gem = StreamState::for_dialect(ProviderDialect::GoogleGemini);
    gem.handle_payload(
        ProviderDialect::GoogleGemini,
        r#"{"event_type":"step.start","index":0,"step":{"type":"google_search_call","id":"gs_f"}}"#,
        &mut |_| {},
        &mut |_| {},
    );
    assert!(gem.has_active_server_tools());
    gem.handle_payload(
        ProviderDialect::GoogleGemini,
        r#"{"event_type":"interaction.failed","interaction":{"id":"int_f","status":"failed"}}"#,
        &mut |_| {},
        &mut |_| {},
    );
    assert!(!gem.has_active_server_tools());
    Ok(())
}
