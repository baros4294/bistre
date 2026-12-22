//! Unit tests for `wire_stream.rs`.

use super::*;
use crate::providers::wire_fast::try_parse_fast_delta;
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
fn openrouter_reasoning_details_are_kept_raw_and_shown_once() {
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
                serde_json::json!({"type":"reasoning.text","index":0,"format":"anthropic-claude-v1","text":"Plan more","signature":"sig"}),
                serde_json::json!({"type":"reasoning.encrypted","index":1,"id":"tool_1","format":"google-gemini-v1","data":"ENC"}),
            ],
        }]
    );
    assert_eq!(
        st.out.tool_calls.first().map(|c| c.call_id.as_str()),
        Some("tool_1")
    );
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
    assert_eq!(st.out.finish, Some(crate::finish::FinishKind::ToolUse));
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
    assert_eq!(st2.out.finish, Some(crate::finish::FinishKind::ToolUse));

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
fn openai_responses_fast_path_handles_sequence_numbers_and_suppresses_duplicates() {
    let f1 = r#"{"type":"response.output_text.delta","sequence_number":1,"item_id":"msg_1","output_index":0,"content_index":0,"delta":"Hello"}"#;
    let f2 = r#"{"type":"response.output_text.delta","sequence_number":2,"item_id":"msg_1","output_index":0,"content_index":0,"delta":" world"}"#;
    assert!(try_parse_fast_delta(ProviderDialect::OpenAi, f1).is_some());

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
    assert_eq!(st.highest_sequence_number, Some(2));
}

#[test]
fn gemini_fast_path_deduplicates_event_ids_and_terminal_summaries() {
    let d1 = r#"{"event_type":"step.delta","event_id":"ev_1","index":0,"delta":{"type":"thought","thought":"plan "}}"#;
    let d2 = r#"{"event_type":"step.delta","id":"ev_2","index":0,"delta":{"type":"thought","thought":"done"}}"#;
    let t1 = r#"{"event_type":"step.delta","event_id":"ev_3","index":1,"delta":{"type":"text","text":"Hello"}}"#;
    let t2 = r#"{"event_type":"content.delta","id":"ev_4","index":1,"delta":{"type":"text","text":" world"}}"#;
    let summary = r#"{"event_type":"interaction.completed","event_id":"ev_5","interaction":{"id":"int_9","status":"completed","steps":[{"type":"thought","text":"plan done"},{"type":"text","text":"Hello world"}]}}"#;

    for fast_frame in [d1, d2, t1, t2] {
        assert!(try_parse_fast_delta(ProviderDialect::GoogleGemini, fast_frame).is_some());
    }
    assert!(try_parse_fast_delta(ProviderDialect::GoogleGemini, summary).is_none());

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
fn gemini_structural_metadata_frames_bypass_fast_path() {
    let with_interaction_id = r#"{"event_type":"step.delta","interaction_id":"int_bg_1","status":"in_progress","delta":{"type":"text","text":"Hi"}}"#;
    let with_cont_token = r#"{"candidates":[{"content":{"parts":[{"text":" there"}]},"continuationToken":"tok_abc_123"}]}"#;

    assert!(try_parse_fast_delta(ProviderDialect::GoogleGemini, with_interaction_id).is_none());
    assert!(try_parse_fast_delta(ProviderDialect::GoogleGemini, with_cont_token).is_none());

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
    assert!(st.out.background_in_progress);
    assert_eq!(st.out.continuation_token.as_deref(), Some("tok_abc_123"));
}

#[test]
fn chat_and_gemini_fast_path_accepts_null_finish_usage_and_default_tier() {
    let chat_nulls = r#"{"id":"chatcmpl-1","object":"chat.completion.chunk","service_tier":"default","choices":[{"index":0,"delta":{"role":"assistant","content":"Hello"},"finish_reason":null}],"usage":null}"#;
    let chat_spaced =
        r#"{"choices":[{"delta":{"content":" world"},"finish_reason": null}],"usage": null}"#;
    let gemini_nulls = r#"{"candidates":[{"content":{"parts":[{"text":"Hi"}],"role":"model"},"finishReason":null,"index":0}],"usageMetadata":null,"modelVersion":"test-chat-model"}"#;

    let d1 = try_parse_fast_delta(ProviderDialect::CustomOpenAi, chat_nulls);
    assert_eq!(d1.and_then(|d| d.text).as_deref(), Some("Hello"));
    let d2 = try_parse_fast_delta(ProviderDialect::OpenAi, chat_spaced);
    assert_eq!(d2.and_then(|d| d.text).as_deref(), Some(" world"));
    let d3 = try_parse_fast_delta(ProviderDialect::GoogleGemini, gemini_nulls);
    assert_eq!(d3.and_then(|d| d.text).as_deref(), Some("Hi"));
}

#[test]
fn fast_path_rejects_non_null_finish_usage_billed_tier_and_gemini_usage_metadata() {
    let cases = [
        (
            ProviderDialect::CustomOpenAi,
            r#"{"choices":[{"index":0,"delta":{"content":"done"},"finish_reason":"stop"}]}"#,
        ),
        (
            ProviderDialect::CustomOpenAi,
            r#"{"choices":[{"index":0,"delta":{"content":"tok"},"finish_reason":null}],"usage":{"prompt_tokens":10,"completion_tokens":2}}"#,
        ),
        (
            ProviderDialect::OpenAi,
            r#"{"service_tier":"priority","choices":[{"index":0,"delta":{"content":"fast"},"finish_reason":null}]}"#,
        ),
        (
            ProviderDialect::OpenAi,
            r#"{"service_tier":"flex","choices":[{"index":0,"delta":{"content":"flex"},"finish_reason":null}]}"#,
        ),
        (
            ProviderDialect::GoogleGemini,
            r#"{"candidates":[{"content":{"parts":[{"text":"hi"}]},"index":0}],"usageMetadata":{"promptTokenCount":12,"candidatesTokenCount":2}}"#,
        ),
        (
            ProviderDialect::GoogleGemini,
            r#"{"candidates":[{"content":{"parts":[{"text":"end"}]},"finishReason":"STOP","index":0}]}"#,
        ),
    ];
    for (dialect, payload) in cases {
        assert!(
            try_parse_fast_delta(dialect, payload).is_none(),
            "expected fast path rejection for {payload}"
        );
    }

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
    assert_eq!(st.out.finish, Some(crate::finish::FinishKind::Stop));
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
