//! Property tests for provider `/models`, SSE delta, thinking, usage, and terminal parsers.

use bistre_protocol::{ProviderDialect, UsageMetrics};
use proptest::prelude::*;
use serde_json::{Value, json};

use super::wire_parse::{
    delta_of_frame, extract_sse_delta, extract_sse_thinking_delta, is_hard_terminal_frame,
    is_terminal_event, merge_sse_usage, parse_models_payload, thinking_delta_of_frame,
};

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
}
