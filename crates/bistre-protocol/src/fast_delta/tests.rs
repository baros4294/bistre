use std::borrow::Cow;

use super::*;

#[test]
fn fast_text_delta_parses_all_four_dialects_and_bails_on_metadata() {
    let oa = r#"{"type":"response.output_text.delta","sequence_number":7,"delta":"hi"}"#;
    assert_eq!(
        try_parse_fast_text_delta(ProviderDialect::OpenAi, oa),
        Some(FastTextDelta {
            kind: FastDeltaKind::Text,
            text: Cow::Borrowed("hi"),
            openai_seq: Some(7),
            gemini_event_id: None,
            anthropic_block_index: None,
        })
    );

    let ant =
        r#"{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"ok"}}"#;
    assert_eq!(
        try_parse_fast_text_delta(ProviderDialect::Anthropic, ant).map(|d| (d.kind, d.text)),
        Some((FastDeltaKind::Text, Cow::Borrowed("ok")))
    );

    let gem =
        r#"{"event_type":"step.delta","event_id":"ev_1","delta":{"type":"text","text":"gm"}}"#;
    assert_eq!(
        try_parse_fast_text_delta(ProviderDialect::GoogleGemini, gem),
        Some(FastTextDelta {
            kind: FastDeltaKind::Text,
            text: Cow::Borrowed("gm"),
            openai_seq: None,
            gemini_event_id: Some("ev_1"),
            anthropic_block_index: None,
        })
    );

    let gem_gen = r#"{"candidates":[{"content":{"parts":[{"text":"gc"}],"role":"model"}}]}"#;
    assert_eq!(
        try_parse_fast_text_delta(ProviderDialect::GoogleGemini, gem_gen).map(|d| (d.kind, d.text)),
        Some((FastDeltaKind::Text, Cow::Borrowed("gc")))
    );

    let custom =
        r#"{"choices":[{"index":0,"delta":{"content":"cx"},"finish_reason":null}],"usage":null}"#;
    assert_eq!(
        try_parse_fast_text_delta(ProviderDialect::CustomOpenAi, custom).map(|d| (d.kind, d.text)),
        Some((FastDeltaKind::Text, Cow::Borrowed("cx")))
    );

    let custom_done =
        r#"{"choices":[{"index":0,"delta":{"content":"cx"},"finish_reason":"stop"}]}"#;
    assert!(try_parse_fast_text_delta(ProviderDialect::CustomOpenAi, custom_done).is_none());
}

#[test]
fn fast_thinking_delta_parses_all_four_dialects_and_bails_on_signatures() {
    let oa =
        r#"{"type":"response.reasoning_summary_text.delta","sequence_number":3,"delta":"step 1"}"#;
    assert_eq!(
        try_parse_fast_text_delta(ProviderDialect::OpenAi, oa),
        Some(FastTextDelta {
            kind: FastDeltaKind::Thinking,
            text: Cow::Borrowed("step 1"),
            openai_seq: Some(3),
            gemini_event_id: None,
            anthropic_block_index: None,
        })
    );

    let ant = r#"{"type":"content_block_delta","index":2,"delta":{"type":"thinking_delta","thinking":"plan A"}}"#;
    assert_eq!(
        try_parse_fast_text_delta(ProviderDialect::Anthropic, ant),
        Some(FastTextDelta {
            kind: FastDeltaKind::Thinking,
            text: Cow::Borrowed("plan A"),
            openai_seq: None,
            gemini_event_id: None,
            anthropic_block_index: Some(2),
        })
    );

    let gem = r#"{"event_type":"step.delta","event_id":"ev_t","delta":{"type":"thought_summary","content":{"type":"text","text":"Fetching."}}}"#;
    assert_eq!(
        try_parse_fast_text_delta(ProviderDialect::GoogleGemini, gem),
        Some(FastTextDelta {
            kind: FastDeltaKind::Thinking,
            text: Cow::Borrowed("Fetching."),
            openai_seq: None,
            gemini_event_id: Some("ev_t"),
            anthropic_block_index: None,
        })
    );

    let gem_gen = r#"{"candidates":[{"content":{"parts":[{"text":"hmm","thought":true}]}}]}"#;
    assert_eq!(
        try_parse_fast_text_delta(ProviderDialect::GoogleGemini, gem_gen).map(|d| (d.kind, d.text)),
        Some((FastDeltaKind::Thinking, Cow::Borrowed("hmm")))
    );

    let gem_sig = r#"{"candidates":[{"content":{"parts":[{"text":"hmm","thought":true,"thoughtSignature":"sig123"}]}}]}"#;
    assert!(try_parse_fast_text_delta(ProviderDialect::GoogleGemini, gem_sig).is_none());

    let custom = r#"{"choices":[{"index":0,"delta":{"content":null,"reasoning_content":"chain"},"finish_reason":null}]}"#;
    assert_eq!(
        try_parse_fast_text_delta(ProviderDialect::CustomOpenAi, custom).map(|d| (d.kind, d.text)),
        Some((FastDeltaKind::Thinking, Cow::Borrowed("chain")))
    );

    let custom_both =
        r#"{"choices":[{"index":0,"delta":{"content":"hi","reasoning_content":"chain"}}]}"#;
    assert!(try_parse_fast_text_delta(ProviderDialect::CustomOpenAi, custom_both).is_none());
}

#[test]
fn fast_delta_rejects_injected_metadata_and_unknown_keys() {
    let cases = [
        (
            ProviderDialect::OpenAi,
            r#"{"type":"response.output_text.delta","delta":"hi","service_tier":"priority"}"#,
        ),
        (
            ProviderDialect::OpenAi,
            r#"{"type":"response.output_text.delta","delta":"hi","annotations":[{"type":"url_citation","url":"https://a.example"}]}"#,
        ),
        (
            ProviderDialect::OpenAi,
            r#"{"type":"response.output_text.delta","delta":"hi","usage":{"input_tokens":1}}"#,
        ),
        (
            ProviderDialect::OpenAi,
            r#"{"type":"response.output_text.delta","delta":"hi","future_field":1}"#,
        ),
        (
            ProviderDialect::Anthropic,
            r#"{"type":"content_block_delta","index":0,"speed":"fast","delta":{"type":"text_delta","text":"hi"}}"#,
        ),
        (
            ProviderDialect::Anthropic,
            r#"{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"hi","citations":[{"type":"web_search_result_location"}]}}"#,
        ),
        (
            ProviderDialect::Anthropic,
            r#"{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"t","signature":"sig"}}"#,
        ),
        (
            ProviderDialect::GoogleGemini,
            r#"{"event_type":"step.delta","interaction_id":"int_1","delta":{"type":"text","text":"hi"}}"#,
        ),
        (
            ProviderDialect::GoogleGemini,
            r#"{"event_type":"step.delta","usage_metadata":{"total_tokens":5},"delta":{"type":"text","text":"hi"}}"#,
        ),
        (
            ProviderDialect::GoogleGemini,
            r#"{"event_type":"step.delta","delta":{"type":"thought","thought":"plan","thought_signature":"sig_1"}}"#,
        ),
        (
            ProviderDialect::GoogleGemini,
            r#"{"event_type":"step.delta","delta":{"type":"text","text":"hi","annotations":[{"type":"url_citation"}]}}"#,
        ),
        (
            ProviderDialect::GoogleGemini,
            r#"{"candidates":[{"content":{"parts":[{"text":"hi"}]},"groundingMetadata":{"groundingChunks":[]}}]}"#,
        ),
        (
            ProviderDialect::GoogleGemini,
            r#"{"candidates":[{"content":{"parts":[{"text":"hi"}]},"grounding_metadata":{"web_search_queries":["q"]}}]}"#,
        ),
        (
            ProviderDialect::GoogleGemini,
            r#"{"candidates":[{"content":{"parts":[{"text":"hi"}]},"finishReason":"STOP"}]}"#,
        ),
        (
            ProviderDialect::GoogleGemini,
            r#"{"candidates":[{"content":{"parts":[{"text":"hi"}]}}],"usageMetadata":{"totalTokenCount":4}}"#,
        ),
        (
            ProviderDialect::GoogleGemini,
            r#"{"candidates":[{"content":{"parts":[{"text":"hi","thought_signature":"sig_2"}]}}]}"#,
        ),
        (
            ProviderDialect::CustomOpenAi,
            r#"{"choices":[{"index":0,"delta":{"content":"hi","annotations":[{"type":"url_citation"}]}}]}"#,
        ),
        (
            ProviderDialect::CustomOpenAi,
            r#"{"choices":[{"index":0,"delta":{"content":"hi"}}],"citations":["https://a.example"]}"#,
        ),
        (
            ProviderDialect::CustomOpenAi,
            r#"{"choices":[{"index":0,"delta":{"content":"hi"}}],"service_tier":"default"}"#,
        ),
        (
            ProviderDialect::CustomOpenAi,
            r#"{"choices":[{"index":0,"delta":{"content":"hi","unknown_nested":true}}]}"#,
        ),
    ];
    for (dialect, payload) in cases {
        assert!(
            try_parse_fast_text_delta(dialect, payload).is_none(),
            "expected fallback for {dialect:?}: {payload}"
        );
    }
}

#[test]
fn fast_delta_allows_marker_words_in_text_and_null_custom_envelopes() {
    let marker_text = r#"grounding citation "usage" error web_search_result_location"#;
    let oa = serde_json::json!({
        "type": "response.output_text.delta",
        "sequence_number": 9,
        "item_id": "msg_1",
        "output_index": 0,
        "content_index": 0,
        "logprobs": [],
        "delta": marker_text,
    })
    .to_string();
    assert_eq!(
        try_parse_fast_text_delta(ProviderDialect::OpenAi, &oa).map(|d| d.text.into_owned()),
        Some(marker_text.to_owned())
    );

    let ant = serde_json::json!({
        "type": "content_block_delta",
        "index": 0,
        "delta": { "type": "text_delta", "text": marker_text },
    })
    .to_string();
    assert_eq!(
        try_parse_fast_text_delta(ProviderDialect::Anthropic, &ant).map(|d| d.text.into_owned()),
        Some(marker_text.to_owned())
    );

    let gem_int = serde_json::json!({
        "event_type": "step.delta",
        "index": 0,
        "event_id": "ev_m",
        "delta": { "type": "text", "text": marker_text },
    })
    .to_string();
    assert_eq!(
        try_parse_fast_text_delta(ProviderDialect::GoogleGemini, &gem_int)
            .map(|d| d.text.into_owned()),
        Some(marker_text.to_owned())
    );

    let gem_classic = serde_json::json!({
        "candidates": [{ "index": 0, "content": { "role": "model", "parts": [{ "text": marker_text }] } }],
        "modelVersion": "test-chat-model",
    })
    .to_string();
    assert_eq!(
        try_parse_fast_text_delta(ProviderDialect::GoogleGemini, &gem_classic)
            .map(|d| d.text.into_owned()),
        Some(marker_text.to_owned())
    );

    let custom_null = serde_json::json!({
        "id": "chatcmpl-1",
        "object": "chat.completion.chunk",
        "created": 1_700_000_000_u64,
        "model": "test-chat-model",
        "usage": null,
        "choices": [{
            "index": 0,
            "delta": { "role": "assistant", "content": marker_text, "refusal": null },
            "finish_reason": null,
            "native_finish_reason": null,
            "logprobs": null,
        }],
    })
    .to_string();
    assert_eq!(
        try_parse_fast_text_delta(ProviderDialect::CustomOpenAi, &custom_null)
            .map(|d| d.text.into_owned()),
        Some(marker_text.to_owned())
    );

    for rejected in [
        r#"{"choices":[{"index":0,"delta":{"content":"hi","refusal":"nope"},"finish_reason":null}]}"#,
        r#"{"choices":[{"index":0,"delta":{"content":"hi"},"finish_reason":"length"}]}"#,
        r#"{"choices":[{"index":0,"delta":{"content":"hi"},"finish_reason":null}],"usage":{"prompt_tokens":1}}"#,
    ] {
        assert!(
            try_parse_fast_text_delta(ProviderDialect::CustomOpenAi, rejected).is_none(),
            "expected CustomOpenAi fallback for {rejected}"
        );
    }
}
