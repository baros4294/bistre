use crate::ProviderDialect;

use super::*;

fn finish(dialect: ProviderDialect, raw: &str) -> Option<FinishKind> {
    finish_of_payload(dialect, raw)
}

#[test]
fn every_dialect_reports_reply_finish() {
    use ProviderDialect as D;
    assert_eq!(
        finish(
            D::Anthropic,
            r#"{"type":"message_delta","delta":{"stop_reason":"max_tokens"}}"#
        ),
        Some(FinishKind::Length)
    );
    assert_eq!(
        finish(
            D::Anthropic,
            r#"{"type":"message_delta","delta":{"stop_reason":"pause_turn"}}"#
        ),
        Some(FinishKind::PauseTurn)
    );
    assert_eq!(
        finish(
            D::Anthropic,
            r#"{"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}"#
        ),
        Some(FinishKind::Error {
            retryable: true,
            code: "overloaded_error".to_owned()
        })
    );
    assert_eq!(
        finish(
            D::OpenAi,
            r#"{"type":"response.incomplete","response":{"incomplete_details":{"reason":"max_output_tokens"}}}"#
        ),
        Some(FinishKind::Length)
    );
    assert_eq!(
        finish(
            D::CustomOpenAi,
            r#"{"choices":[{"delta":{},"finish_reason":"content_filter"}]}"#
        ),
        Some(FinishKind::Refusal)
    );
    assert_eq!(
        finish(
            D::GoogleGemini,
            r#"{"candidates":[{"finishReason":"SAFETY"}]}"#
        ),
        Some(FinishKind::Refusal)
    );
    assert_eq!(
        finish(
            D::GoogleGemini,
            r#"{"event_type":"interaction.requires_action","interaction":{"id":"i1","status":"requires_action"}}"#
        ),
        Some(FinishKind::ToolUse)
    );
    assert_eq!(
        finish(
            D::GoogleGemini,
            r#"{"event_type":"interaction.completed","interaction":{"id":"i2","status":"requires_action"}}"#
        ),
        Some(FinishKind::ToolUse)
    );
    assert_eq!(
        finish(
            D::CustomOpenAi,
            r#"{"error":{"message":"model not found","code":"model_not_found"}}"#
        ),
        Some(FinishKind::Error {
            retryable: false,
            code: "model_not_found".to_owned()
        })
    );
}

#[test]
fn provider_reasons_bounded_no_forge() {
    assert_eq!(
        provider_reason(r#"{"error":{"message":"model x;retry_after_ms=1 not found\n"}}"#)
            .as_deref(),
        Some("model x,retry_after_ms,1 not found")
    );
    let long = format!(r#"{{"error":{{"message":"{}"}}}}"#, "a".repeat(500));
    assert_eq!(
        provider_reason(&long).map(|r| r.chars().count()),
        Some(MAX_REASON_CHARS)
    );
    assert_eq!(provider_reason("not json"), None);
}

#[test]
fn anthropic_plain_json_message_preserves_stop_reason() {
    use ProviderDialect as D;
    let cases = [
        ("end_turn", FinishKind::Stop),
        ("max_tokens", FinishKind::Length),
        (
            "model_context_window_exceeded",
            FinishKind::ContextWindowExceeded,
        ),
        ("tool_use", FinishKind::ToolUse),
        ("pause_turn", FinishKind::PauseTurn),
        ("refusal", FinishKind::Refusal),
    ];
    for (reason, expected) in cases {
        let raw = format!(
            r#"{{"type":"message","stop_reason":"{reason}","content":[{{"type":"text","text":"hi"}}]}}"#
        );
        assert_eq!(finish(D::Anthropic, &raw), Some(expected));
    }
}

#[test]
fn stream_terminal_transitions_are_monotonic() {
    let mut term = StreamTerminal::default();
    assert!(!term.is_seen());
    assert!(!term.is_hard());

    term.mark_soft();
    assert_eq!(term, StreamTerminal::Soft);
    assert!(term.is_seen());
    assert!(!term.is_hard());

    term.mark_hard();
    assert_eq!(term, StreamTerminal::Hard);
    assert!(term.is_seen());
    assert!(term.is_hard());

    // Soft cannot downgrade Hard back to Soft.
    term.mark_soft();
    assert_eq!(term, StreamTerminal::Hard);
}

#[test]
fn error_parts_and_messages_handle_whitespace_nested_strings_and_sse_plain_text() {
    assert_eq!(
        error_kind_from_parts(Some("   "), Some("ERROR"), Some("503")),
        FinishKind::Error {
            retryable: true,
            code: "503".to_owned(),
        }
    );
    assert_eq!(
        error_kind_from_parts(Some("   "), Some(""), None),
        FinishKind::Error {
            retryable: false,
            code: "error".to_owned(),
        }
    );
    assert_eq!(
        provider_reason(r#"{"error":{"message":"   "},"response":{"error":"Upstream timeout"}}"#)
            .as_deref(),
        Some("Upstream timeout")
    );
    assert_eq!(
        finish(
            ProviderDialect::GoogleGemini,
            r#"{"event_type":"interaction.failed","interaction":{"status":"failed","error":"429 rate limit exceeded"}}"#
        ),
        Some(FinishKind::Error {
            retryable: true,
            code: "429 rate limit exceeded".to_owned(),
        })
    );
    assert_eq!(
        finish_of_payload_with_event(
            ProviderDialect::OpenAi,
            Some("ERROR"),
            "502 Bad Gateway;upstream=1\n"
        ),
        Some(FinishKind::Error {
            retryable: true,
            code: "502 Bad Gateway,upstream,1".to_owned(),
        })
    );
}
