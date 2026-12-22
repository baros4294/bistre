//! Deterministic raw-byte provider-quirk SSE corpus replay suite.
//!
//! Feeds anonymized raw `.sse` byte fixtures through [`SseFramer::push_frames`] +
//! [`StreamState::handle_frame`] across chunk boundaries to verify cross-dialect self-healing.

use std::path::PathBuf;

use bistre_protocol::ProviderDialect;
use serde_json::{Value, json};

use crate::finish::FinishKind;
use crate::replay_policy::ReasoningBlock;
use crate::sse::{SseFrame, SseFramer};
use crate::wire_stream::StreamState;

type TestResult = Result<(), Box<dyn std::error::Error>>;
type ReplayOutcome = (StreamState, Vec<SseFrame>, String, String);

fn finish_error(state: &StreamState) -> Option<(bool, &str)> {
    match &state.out.finish {
        Some(FinishKind::Error { retryable, code }) => Some((*retryable, code.as_str())),
        _ => None,
    }
}

fn read_fixture(
    dialect: ProviderDialect,
    name: &str,
) -> Result<Vec<u8>, Box<dyn std::error::Error>> {
    let path = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("fixtures")
        .join("sse")
        .join(dialect.as_str())
        .join(format!("{name}.sse"));
    std::fs::read(&path).map_err(|e| format!("failed to read {}: {e}", path.display()).into())
}

fn replay_raw_bytes(
    dialect: ProviderDialect,
    raw: &[u8],
    chunk_size: usize,
) -> Result<ReplayOutcome, Box<dyn std::error::Error>> {
    let mut framer = SseFramer::new();
    let mut state = StreamState::default();
    let mut emitted = Vec::new();
    let mut streamed_text = String::new();
    let mut streamed_thinking = String::new();
    let step = chunk_size.max(1);
    for chunk in raw.chunks(step) {
        let batch = framer
            .push_frames(chunk)
            .map_err(|e| format!("sse push_frames failed: {e:?}"))?;
        for frame in batch {
            state.handle_frame(
                dialect,
                &frame,
                &mut |d| streamed_text.push_str(d),
                &mut |t| streamed_thinking.push_str(t),
            );
            emitted.push(frame);
        }
    }
    for frame in framer.finish_frames() {
        state.handle_frame(
            dialect,
            &frame,
            &mut |d| streamed_text.push_str(d),
            &mut |t| streamed_thinking.push_str(t),
        );
        emitted.push(frame);
    }
    state.finalize(dialect);
    Ok((state, emitted, streamed_text, streamed_thinking))
}

#[test]
fn replays_sse_event_error_and_numeric_502_with_headers() -> TestResult {
    let raw = read_fixture(ProviderDialect::CustomOpenAi, "quirk_sse_event_error_502")?;
    for chunk_size in [7, raw.len()] {
        let (state, emitted, _, _) =
            replay_raw_bytes(ProviderDialect::CustomOpenAi, &raw, chunk_size)?;
        assert_eq!(emitted.len(), 1);
        let first = emitted.first().ok_or("expected one SSE frame")?;
        assert_eq!(first.event.as_deref(), Some("error"));
        assert_eq!(first.id.as_deref(), Some("err_502"));
        assert_eq!(finish_error(&state), Some((true, "502")));
        assert!(state.terminal.is_seen());
    }
    Ok(())
}

#[test]
fn replays_openrouter_redacted_placeholder_and_finish_reason_error() -> TestResult {
    let raw = read_fixture(
        ProviderDialect::CustomOpenAi,
        "quirk_openrouter_finish_error_and_redacted",
    )?;
    for chunk_size in [11, raw.len()] {
        let (state, _, text, thinking) =
            replay_raw_bytes(ProviderDialect::CustomOpenAi, &raw, chunk_size)?;
        assert_eq!(text, "Partial answer");
        assert_eq!(state.out.full_text, "Partial answer");
        assert_eq!(thinking, "");
        assert_eq!(state.out.thinking_text, "");
        assert_eq!(finish_error(&state), Some((true, "error")));
    }
    Ok(())
}

#[test]
fn replays_string_error_envelope_and_openai_response_error_429() -> TestResult {
    let raw_str = read_fixture(ProviderDialect::CustomOpenAi, "quirk_string_error_429")?;
    let (st_str, _, _, _) = replay_raw_bytes(ProviderDialect::CustomOpenAi, &raw_str, 9)?;
    assert!(matches!(finish_error(&st_str), Some((true, _))));
    assert!(st_str.terminal.is_seen());

    let raw_oai = read_fixture(ProviderDialect::OpenAi, "quirk_response_error_429")?;
    let (st_oai, emitted, _, _) = replay_raw_bytes(ProviderDialect::OpenAi, &raw_oai, 9)?;
    assert_eq!(
        emitted.first().and_then(|f| f.event.as_deref()),
        Some("response.error")
    );
    assert_eq!(
        emitted.first().and_then(|f| f.id.as_deref()),
        Some("resp_err_429")
    );
    assert_eq!(finish_error(&st_oai), Some((true, "429")));
    assert!(st_oai.terminal.is_seen());
    Ok(())
}

#[test]
fn replays_chat_tool_index_reset_repeated_prefix_and_json_repair_without_done() -> TestResult {
    let raw = read_fixture(
        ProviderDialect::CustomOpenAi,
        "quirk_tool_index_reset_and_repeated_prefix",
    )?;
    for chunk_size in [13, raw.len()] {
        let (state, _, _, _) = replay_raw_bytes(ProviderDialect::CustomOpenAi, &raw, chunk_size)?;
        assert!(state.terminal.is_seen());
        assert!(state.out.dropped_incomplete_tool_calls);
        let calls = &state.out.tool_calls;
        assert_eq!(calls.len(), 2);
        let c0 = calls.first().ok_or("expected first tool call")?;
        assert_eq!(c0.call_id, "call_a");
        assert_eq!(c0.name, "reread");
        let args0: Value = serde_json::from_str(&c0.arguments_json)?;
        assert_eq!(args0, json!({"path": "a.rs"}));
        let c1 = calls.get(1).ok_or("expected second tool call")?;
        assert_eq!(c1.call_id, "call_b");
        assert_eq!(c1.name, "write");
        let args1: Value = serde_json::from_str(&c1.arguments_json)?;
        assert_eq!(args1, json!({"path": "b.rs"}));
    }
    Ok(())
}

#[test]
fn replays_openai_completed_pending_slots_with_validation_and_repair() -> TestResult {
    let raw = read_fixture(ProviderDialect::OpenAi, "quirk_completed_pending_slots")?;
    let (state, _, _, _) = replay_raw_bytes(ProviderDialect::OpenAi, &raw, 17)?;
    assert!(state.terminal.is_seen());
    assert!(state.out.dropped_incomplete_tool_calls);
    let calls = &state.out.tool_calls;
    assert_eq!(calls.len(), 1);
    let c0 = calls.first().ok_or("expected repaired tool call")?;
    assert_eq!(c0.call_id, "call_repair");
    assert_eq!(c0.name, "shell");
    let parsed: Value = serde_json::from_str(&c0.arguments_json)?;
    assert_eq!(parsed, json!({"cmd": "ls"}));
    Ok(())
}

#[test]
fn replays_anthropic_duplicate_index_flush_and_eof_tool_finalization() -> TestResult {
    let raw = read_fixture(ProviderDialect::Anthropic, "quirk_dup_index_and_eof_tool")?;
    for chunk_size in [19, raw.len()] {
        let (state, _, _, thinking) =
            replay_raw_bytes(ProviderDialect::Anthropic, &raw, chunk_size)?;
        assert!(state.terminal.is_seen());
        assert_eq!(thinking, "Checking files");
        assert_eq!(
            state.out.reasoning_blocks.as_slice(),
            &[ReasoningBlock::AnthropicThinking {
                thinking: "Checking files".to_owned(),
                signature: "sig_anth_q1".to_owned(),
            }]
        );
        let calls = &state.out.tool_calls;
        assert_eq!(calls.len(), 1);
        let c0 = calls
            .first()
            .ok_or("expected finalized anthropic tool call")?;
        assert_eq!(c0.call_id, "toolu_q1");
        assert_eq!(c0.name, "read_file");
        let parsed: Value = serde_json::from_str(&c0.arguments_json)?;
        assert_eq!(parsed, json!({"path": "src/lib.rs"}));
    }
    Ok(())
}

#[test]
fn replays_gemini_nested_partial_args_json_paths() -> TestResult {
    let raw = read_fixture(ProviderDialect::GoogleGemini, "quirk_nested_partial_args")?;
    for chunk_size in [15, raw.len()] {
        let (state, _, _, _) = replay_raw_bytes(ProviderDialect::GoogleGemini, &raw, chunk_size)?;
        assert!(state.terminal.is_seen());
        let calls = &state.out.tool_calls;
        assert_eq!(calls.len(), 1);
        let c0 = calls.first().ok_or("expected gemini tool call")?;
        assert_eq!(c0.call_id, "gem_fc_1");
        assert_eq!(c0.name, "search_files");
        let parsed: Value = serde_json::from_str(&c0.arguments_json)?;
        assert_eq!(
            parsed,
            json!({
                "filter": {
                    "path": "src/lib.rs",
                    "recursive": true
                },
                "limit": 25,
                "note": null
            })
        );
    }
    Ok(())
}
