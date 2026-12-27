//! Property tests for provider `/models`, SSE delta, thinking, usage, and terminal parsers.

use bistre_protocol::{ProviderDialect, UsageMetrics, try_parse_fast_text_delta};
use proptest::prelude::*;
use serde_json::{Value, json};

use super::wire_parse::{
    delta_of_frame, extract_sse_delta, extract_sse_thinking_delta, is_hard_terminal_frame,
    is_terminal_event, merge_sse_usage, parse_models_payload, thinking_delta_of_frame,
};
use super::wire_stream::StreamState;

fn arb_dialect() -> impl Strategy<Value = ProviderDialect> {
    prop_oneof![
        Just(ProviderDialect::OpenAi),
        Just(ProviderDialect::GoogleGemini),
        Just(ProviderDialect::Anthropic),
        Just(ProviderDialect::CustomOpenAi),
    ]
}

fn arb_json_value() -> impl Strategy<Value = Value> {
    let leaf = prop_oneof![
        Just(Value::Null),
        any::<bool>().prop_map(Value::Bool),
        any::<i64>().prop_map(|n| Value::Number(n.into())),
        ".{0,32}".prop_map(Value::String),
    ];
    leaf.prop_recursive(3, 32, 6, |inner| {
        prop_oneof![
            prop::collection::vec(inner.clone(), 0..6).prop_map(Value::Array),
            prop::collection::btree_map("[a-z_]{1,16}", inner, 0..6)
                .prop_map(|m| Value::Object(m.into_iter().collect())),
        ]
    })
}

proptest! {
    /// Arbitrary strings and arbitrary JSON values never panic in any dialect's wire parser.
    #[test]
    fn arbitrary_payloads_never_panic_across_all_dialects(
        dialect in arb_dialect(),
        raw in ".{0,256}",
        val in arb_json_value(),
    ) {
        let _delta_raw = extract_sse_delta(dialect, &raw);
        let _think_raw = extract_sse_thinking_delta(dialect, &raw);
        let _term_raw = is_terminal_event(dialect, &raw);

        let mut usage = UsageMetrics::default();
        merge_sse_usage(dialect, &raw, &mut usage);

        let _delta_val = delta_of_frame(dialect, &val);
        let _think_val = thinking_delta_of_frame(dialect, &val);
        let _hard = is_hard_terminal_frame(dialect, &val);

        let models = parse_models_payload(dialect, &val);
        let is_sorted_unique = models.windows(2).all(|w| {
            w.first().zip(w.get(1)).is_some_and(|(a, b)| a.id < b.id)
        });
        prop_assert!(is_sorted_unique);
    }

    /// Valid text delta envelopes round-trip their exact text across all 4 dialects.
    #[test]
    fn structured_text_deltas_extract_exact_text(
        dialect in arb_dialect(),
        text in ".{1,64}",
    ) {
        let frame = match dialect {
            ProviderDialect::OpenAi => json!({
                "type": "response.output_text.delta",
                "delta": text,
            }),
            ProviderDialect::Anthropic => json!({
                "type": "content_block_delta",
                "delta": { "type": "text_delta", "text": text },
            }),
            ProviderDialect::GoogleGemini => json!({
                "event_type": "step.delta",
                "delta": { "type": "text", "text": text },
            }),
            ProviderDialect::CustomOpenAi => json!({
                "choices": [{ "delta": { "content": text } }],
            }),
            ProviderDialect::Unknown => json!({}),
        };
        prop_assert_eq!(delta_of_frame(dialect, &frame), Some(text));
    }

    /// `[DONE]` is always terminal for every dialect regardless of surrounding whitespace.
    #[test]
    fn done_sentinel_is_always_terminal(
        dialect in arb_dialect(),
        pad_l in "[ \t\r\n]{0,4}",
        pad_r in "[ \t\r\n]{0,4}",
    ) {
        let sentinel = format!("{pad_l}[DONE]{pad_r}");
        prop_assert!(is_terminal_event(dialect, &sentinel));
    }

    /// Whenever `try_parse_fast_text_delta` accepts a frame, `StreamState::handle_payload`
    /// matches full `Value` decoding (`handle_payload_without_fast_path`) identically.
    #[test]
    fn fast_delta_matches_full_decode_across_all_dialects(
        shape in 0_u8..10,
        seq in 1_u64..1000,
        text in "(grounding|citation|\"usage\"|error|plain|hello) .{0,48}",
    ) {
        let (dialect, frame) = build_fast_delta_frame(shape, seq, &text);
        let payload = frame.to_string();
        prop_assert!(
            try_parse_fast_text_delta(dialect, &payload).is_some(),
            "expected fast-path hit for {dialect:?}: {payload}"
        );
        let (fast_out, fast_vis, fast_think) = run_single_frame(dialect, &payload, true);
        let (full_out, full_vis, full_think) = run_single_frame(dialect, &payload, false);
        prop_assert_eq!(fast_vis, full_vis);
        prop_assert_eq!(fast_think, full_think);
        prop_assert_eq!(fast_out, full_out);
    }

    /// Injecting any metadata or arbitrary unknown key into a fast-delta frame forces fallback.
    #[test]
    fn fast_delta_rejects_injected_metadata_keys_across_all_dialects(
        shape in 0_u8..10,
        key in prop_oneof![
            Just("groundingMetadata".to_owned()),
            Just("groundingChunks".to_owned()),
            Just("grounding_metadata".to_owned()),
            Just("thought_signature".to_owned()),
            Just("thoughtSignature".to_owned()),
            Just("signature".to_owned()),
            Just("interaction_id".to_owned()),
            Just("usage_metadata".to_owned()),
            Just("usageMetadata".to_owned()),
            Just("url_citation".to_owned()),
            Just("citations".to_owned()),
            Just("web_search_result_location".to_owned()),
            Just("annotations".to_owned()),
            Just("service_tier".to_owned()),
            Just("speed".to_owned()),
            Just("finishReason".to_owned()),
            "x_unknown_[a-z]{1,8}",
        ],
        nested in any::<bool>(),
    ) {
        let (dialect, mut frame) = build_fast_delta_frame(shape, 1, "hello");
        inject_key(&mut frame, &key, nested);
        let payload = frame.to_string();
        prop_assert!(
            try_parse_fast_text_delta(dialect, &payload).is_none(),
            "expected fallback for {dialect:?} with injected key `{key}` (nested={nested}): {payload}"
        );
    }
}

fn build_fast_delta_frame(shape: u8, seq: u64, text: &str) -> (ProviderDialect, Value) {
    match shape {
        0 => (
            ProviderDialect::OpenAi,
            json!({
                "type": "response.output_text.delta",
                "sequence_number": seq,
                "item_id": "msg_1",
                "output_index": 0,
                "content_index": 0,
                "logprobs": [],
                "delta": text,
            }),
        ),
        1 => (
            ProviderDialect::OpenAi,
            json!({
                "type": "response.reasoning_summary_text.delta",
                "sequence_number": seq,
                "item_id": "rs_1",
                "output_index": 0,
                "summary_index": 0,
                "delta": text,
            }),
        ),
        2 => (
            ProviderDialect::Anthropic,
            json!({
                "type": "content_block_delta",
                "index": 0,
                "delta": { "type": "text_delta", "text": text },
            }),
        ),
        3 => (
            ProviderDialect::Anthropic,
            json!({
                "type": "content_block_delta",
                "index": 1,
                "delta": { "type": "thinking_delta", "thinking": text },
            }),
        ),
        4 => (
            ProviderDialect::GoogleGemini,
            json!({
                "event_type": "step.delta",
                "event_id": format!("ev_{seq}"),
                "index": 0,
                "delta": { "type": "text", "text": text },
            }),
        ),
        5 => (
            ProviderDialect::GoogleGemini,
            json!({
                "event_type": "content.delta",
                "event_id": format!("ev_{seq}"),
                "delta": { "type": "thought_summary", "content": { "type": "text", "text": text } },
            }),
        ),
        6 => (
            ProviderDialect::GoogleGemini,
            json!({
                "candidates": [{ "index": 0, "content": { "role": "model", "parts": [{ "text": text }] } }],
                "modelVersion": "test-chat-model",
            }),
        ),
        7 => (
            ProviderDialect::GoogleGemini,
            json!({
                "candidates": [{ "index": 0, "content": { "role": "model", "parts": [{ "text": text, "thought": true }] } }],
            }),
        ),
        8 => (
            ProviderDialect::CustomOpenAi,
            json!({
                "id": "chatcmpl-prop",
                "object": "chat.completion.chunk",
                "created": seq,
                "model": "test-chat-model",
                "usage": null,
                "choices": [{
                    "index": 0,
                    "delta": { "role": "assistant", "content": text, "refusal": null },
                    "finish_reason": null,
                    "native_finish_reason": null,
                    "logprobs": null,
                }],
            }),
        ),
        _ => (
            ProviderDialect::CustomOpenAi,
            json!({
                "usage": null,
                "choices": [{
                    "index": 0,
                    "delta": { "content": null, "reasoning_content": text, "refusal": null },
                    "finish_reason": null,
                }],
            }),
        ),
    }
}

fn inject_key(frame: &mut Value, key: &str, nested: bool) {
    if nested {
        if let Some(delta) = frame.get_mut("delta").and_then(Value::as_object_mut) {
            delta.insert(key.to_owned(), json!("injected"));
            return;
        }
        if let Some(cand) = frame
            .pointer_mut("/candidates/0")
            .and_then(Value::as_object_mut)
        {
            cand.insert(key.to_owned(), json!("injected"));
            return;
        }
        if let Some(delta) = frame
            .pointer_mut("/choices/0/delta")
            .and_then(Value::as_object_mut)
        {
            delta.insert(key.to_owned(), json!("injected"));
            return;
        }
    }
    if let Some(obj) = frame.as_object_mut() {
        obj.insert(key.to_owned(), json!("injected"));
    }
}

fn run_single_frame(
    dialect: ProviderDialect,
    payload: &str,
    use_fast_path: bool,
) -> (crate::wire_stream::StreamOutcome, String, String) {
    let mut state = StreamState::default();
    let mut visible = String::new();
    let mut thinking = String::new();
    if use_fast_path {
        state.handle_payload(dialect, payload, &mut |d| visible.push_str(d), &mut |t| {
            thinking.push_str(t);
        });
    } else {
        state.handle_payload_without_fast_path(
            dialect,
            payload,
            &mut |d| visible.push_str(d),
            &mut |t| {
                thinking.push_str(t);
            },
        );
    }
    state.finalize(dialect);
    (state.out, visible, thinking)
}
