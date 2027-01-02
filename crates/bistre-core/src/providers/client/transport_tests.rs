//! Unit tests verifying cancelled SSE stream finalization short-circuits cleanly.

use std::sync::{Arc, Mutex};

use bistre_protocol::replay::{ExchangeTerminal, ReplayLineage, ReplayRecorder};
use bistre_protocol::{GenerationParams, ProviderDialect, lock_or_recover};

use super::{StreamCallbacks, finish_sse_stream};
use crate::providers::client::{
    AtomicStopSignal, StreamCompletionRequest, StreamRequestOptions, build_http_client,
    stream_completion, trigger_cancel,
};
use crate::run_machine::wire_tap::{WireExchangeTap, WireTapInit};
use crate::sse::SseFramer;
use crate::test_support::{MockServer, Scripted, keys, provider};
use crate::wire_stream::{StreamDisposition, StreamState};

type TestResult = Result<(), Box<dyn std::error::Error>>;

#[test]
fn finish_sse_stream_short_circuits_on_cancel() -> TestResult {
    let mut sse = SseFramer::new();
    let pre_frames = sse.push_frames(
        b"data: {\"type\":\"response.reasoning_summary_text.delta\",\"delta\":\"buffered-after-cancel\"}\n",
    )?;
    assert_eq!(pre_frames.len(), 0);

    let mut state = StreamState::default();
    let norm = state.text_norm.push("hello\r");
    assert_eq!(norm, "hello");

    let mut noop_delta = |_: &str| {};
    let mut noop_thinking = |_: &str| {};
    let partial_tool = concat!(
        "data: {\"type\":\"response.output_item.added\",\"output_index\":0,",
        "\"item\":{\"type\":\"function_call\",\"id\":\"fc_1\",\"call_id\":\"call_1\",\"name\":\"read_file\"}}\n\n",
        "data: {\"type\":\"response.function_call_arguments.delta\",\"output_index\":0,",
        "\"item_id\":\"fc_1\",\"delta\":\"{\\\"path\\\":\\\"a.rs\\\"}\"}\n\n",
    );
    let mut setup_sse = SseFramer::new();
    for frame in setup_sse.push_frames(partial_tool.as_bytes())? {
        state.handle_frame(
            ProviderDialect::OpenAi,
            &frame,
            &mut noop_delta,
            &mut noop_thinking,
        );
    }
    assert_eq!(state.out.tool_calls.len(), 0);
    state.out.disposition = StreamDisposition::Cancelled;

    let recorder = Arc::new(Mutex::new(ReplayRecorder::new(
        "cancel-short-circuit".to_owned(),
        ReplayLineage::default(),
    )));
    let mut wire_tap = WireExchangeTap::new(WireTapInit {
        recorder: Some(Arc::clone(&recorder)),
        private_requests: false,
        request_id: "req-cancel-unit",
        dialect: ProviderDialect::OpenAi,
        model: "test-chat-model",
        system_prompt: "",
        history: &[],
        tools_wire: None,
        previous_server_id: None,
    });

    let mut post_deltas = Vec::new();
    let mut post_thinking = Vec::new();
    let mut on_delta = |s: &str| post_deltas.push(s.to_owned());
    let mut on_thinking = |s: &str| post_thinking.push(s.to_owned());
    let mut callbacks = StreamCallbacks {
        on_delta: &mut on_delta,
        on_thinking: &mut on_thinking,
        tool_call_hook: None,
    };

    let outcome = finish_sse_stream(
        ProviderDialect::OpenAi,
        sse,
        &mut state,
        &mut wire_tap,
        &mut callbacks,
    )?;

    assert!(outcome.is_cancelled());
    assert_eq!(post_deltas, Vec::<String>::new());
    assert_eq!(post_thinking, Vec::<String>::new());
    assert_eq!(outcome.tool_calls.len(), 0);
    assert_eq!(outcome.full_text, "\n");

    let bundle = lock_or_recover(&recorder, "rec").clone().seal()?;
    assert_eq!(bundle.exchanges.len(), 1);
    let exchange = bundle
        .exchanges
        .first()
        .ok_or("missing recorded exchange")?;
    assert_eq!(exchange.frames.len(), 0);
    assert_eq!(
        exchange.terminal,
        ExchangeTerminal::Cancelled { at_frame: Some(0) }
    );
    Ok(())
}

#[tokio::test]
async fn mid_stream_cancel_emits_zero_post_cancel_callbacks_skips() -> TestResult {
    let body = concat!(
        "data: {\"type\":\"response.output_text.delta\",\"delta\":\"hello\\r\"}\n\n",
        "data: {\"type\":\"response.output_item.added\",\"output_index\":0,",
        "\"item\":{\"type\":\"function_call\",\"id\":\"fc_2\",\"call_id\":\"call_2\",\"name\":\"read_file\"}}\n\n",
        "data: {\"type\":\"response.function_call_arguments.delta\",\"output_index\":0,",
        "\"item_id\":\"fc_2\",\"delta\":\"{\\\"path\\\":\\\"b.rs\\\"}\"}\n\n",
        "data: {\"type\":\"response.output_text.delta\",\"delta\":\"leaked-post-cancel\"}",
    );
    let server = MockServer::start(vec![Scripted::sse(body).then_hang()]).await?;
    let recorder = Arc::new(Mutex::new(ReplayRecorder::new(
        "cancel-mid-stream".to_owned(),
        ReplayLineage::default(),
    )));
    let opts = StreamRequestOptions {
        private_requests: false,
        replay_recorder: Some(Arc::clone(&recorder)),
        ..StreamRequestOptions::default()
    };
    let cancel_flag = AtomicStopSignal::new();
    let prov = provider(ProviderDialect::OpenAi, server.base());
    let key_ring = keys(&["sk-test-key"]);
    let client = build_http_client()?;

    let mut deltas = Vec::new();
    let mut thinking = Vec::new();
    let outcome = stream_completion(
        StreamCompletionRequest {
            client: &client,
            provider: &prov,
            keys: &key_ring,
            model: "test-chat-model",
            system_prompt: "",
            history: &[],
            gen_params: GenerationParams::default(),
            data_dir: None,
            options: &opts,
            cancel_flag: &cancel_flag,
        },
        |delta| {
            deltas.push(delta.to_owned());
            trigger_cancel(&cancel_flag);
        },
        |thought| {
            thinking.push(thought.to_owned());
        },
    )
    .await?;

    assert!(outcome.is_cancelled());
    assert_eq!(deltas, vec!["hello".to_owned()]);
    assert_eq!(thinking, Vec::<String>::new());
    assert_eq!(outcome.tool_calls.len(), 0);
    assert_eq!(outcome.full_text, "hello\n");

    let bundle = lock_or_recover(&recorder, "rec").clone().seal()?;
    assert_eq!(bundle.exchanges.len(), 1);
    let exchange = bundle
        .exchanges
        .first()
        .ok_or("missing recorded exchange")?;
    assert_eq!(
        exchange.terminal,
        ExchangeTerminal::Cancelled {
            at_frame: Some(u32::try_from(exchange.frames.len())?),
        }
    );
    assert!(
        exchange
            .frames
            .iter()
            .all(|f| !f.data.contains("leaked-post-cancel"))
    );
    Ok(())
}

#[tokio::test]
async fn cancelled_sse_stream_finalizes_text_reasoning_grounding() -> TestResult {
    let mut sse = SseFramer::new();
    let unread = sse.push_frames(
        b"data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"unread-after-cancel\"}]}}]}\n",
    )?;
    assert_eq!(unread.len(), 0);

    let mut state = StreamState::for_dialect(ProviderDialect::GoogleGemini);
    let mut setup_sse = SseFramer::new();
    let pre_cancel_frames = concat!(
        "data: {\"candidates\":[{\"content\":{\"parts\":[{\"thought\":true,\"text\":\"plan step\",\"thoughtSignature\":\"sig_1\"}]}}]}\n\n",
        "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"answer\\r\"}]},\"groundingMetadata\":{\"webSearchQueries\":[\"rust\"],\"groundingChunks\":[{\"web\":{\"uri\":\"https://rust-lang.org/\",\"title\":\"Rust\"}}]}}]}\n\n",
        "data: {\"candidates\":[{\"content\":{\"parts\":[{\"functionCall\":{\"id\":\"fc_partial\",\"name\":\"read_file\",\"willContinue\":true,\"partialArgs\":[{\"jsonPath\":\"$.path\",\"stringValue\":\"a.rs\"}]}}]}}]}\n\n",
    );
    let mut noop_delta = |_: &str| {};
    let mut noop_thinking = |_: &str| {};
    for frame in setup_sse.push_frames(pre_cancel_frames.as_bytes())? {
        state.handle_frame(
            ProviderDialect::GoogleGemini,
            &frame,
            &mut noop_delta,
            &mut noop_thinking,
        );
        tokio::time::sleep(std::time::Duration::from_millis(2)).await;
    }
    state.out.disposition = StreamDisposition::Cancelled;

    let mut wire_tap = WireExchangeTap::new(WireTapInit {
        recorder: None,
        private_requests: true,
        request_id: "req-cancel-finalize",
        dialect: ProviderDialect::GoogleGemini,
        model: "gemini-2.5-pro",
        system_prompt: "",
        history: &[],
        tools_wire: None,
        previous_server_id: None,
    });
    let mut post_deltas = Vec::new();
    let mut post_thinking = Vec::new();
    let mut on_delta = |s: &str| post_deltas.push(s.to_owned());
    let mut on_thinking = |s: &str| post_thinking.push(s.to_owned());
    let mut callbacks = StreamCallbacks {
        on_delta: &mut on_delta,
        on_thinking: &mut on_thinking,
        tool_call_hook: None,
    };

    let outcome = finish_sse_stream(
        ProviderDialect::GoogleGemini,
        sse,
        &mut state,
        &mut wire_tap,
        &mut callbacks,
    )?;
    assert!(outcome.is_cancelled());
    assert_eq!(post_deltas, Vec::<String>::new());
    assert_eq!(post_thinking, Vec::<String>::new());
    assert_eq!(outcome.full_text, "answer\n");
    assert_eq!(outcome.reasoning_blocks.len(), 1);
    assert_eq!(outcome.grounding.len(), 1);
    assert!(outcome.decode_ms > 0);
    assert_eq!(outcome.tool_calls, Vec::new());
    assert!(outcome.dropped_incomplete_tool_calls);
    Ok(())
}
