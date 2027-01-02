//! SSE chunk reading, idle/resume stall handling, frame decoding, and stream finalization.

use std::time::Instant;

#[cfg(any(test, feature = "replay-harness"))]
use bistre_protocol::DiagnosticKey;
use bistre_protocol::{BistreResult, ProviderDialect};

use super::lifecycle::{
    resume_epoch, stalled_across_resume_on, subscribe_resume_watch, until_cancelled,
};
use super::stream::StreamCompletionRequest;
use crate::providers::idle_timeout::StreamIdleTracker;
use crate::replay_policy::StoredToolCall;
#[cfg(any(test, feature = "replay-harness"))]
use crate::run_machine::wire_tap::WireExchangeTap;
use crate::sse::SseFramer;
use crate::tool_spill::err_stream;
use crate::wire_stream::{StreamDisposition, StreamOutcome, StreamState};
use bistre_platform::http_clients::HttpResponse;

pub(super) type ToolCallHook<'a> = &'a mut (dyn FnMut(usize, &StoredToolCall) + Send);

pub(super) struct StreamCallbacks<'a> {
    pub(super) on_delta: &'a mut (dyn FnMut(&str) + Send),
    pub(super) on_thinking: &'a mut (dyn FnMut(&str) + Send),
    pub(super) tool_call_hook: Option<ToolCallHook<'a>>,
}

fn notify_ready_tool_calls(
    state: &StreamState,
    emitted_tool_calls: &mut usize,
    callbacks: &mut StreamCallbacks<'_>,
) {
    let Some(cb) = callbacks.tool_call_hook.as_deref_mut() else {
        *emitted_tool_calls = state.out.tool_calls.len();
        return;
    };
    while *emitted_tool_calls < state.out.tool_calls.len() {
        let idx = *emitted_tool_calls;
        if let Some(call) = state.out.tool_calls.get(idx) {
            cb(idx, call);
        }
        *emitted_tool_calls = idx.saturating_add(1);
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum StreamFailureKind {
    IdleTimeout,
    ResumeStall,
    StreamIo,
}

impl StreamFailureKind {
    const fn detail_code(self) -> &'static str {
        match self {
            Self::IdleTimeout => "idle_timeout",
            Self::ResumeStall => "resume_stall",
            Self::StreamIo => "stream_io",
        }
    }
}

enum StreamWaitOutcome {
    Cancelled,
    Chunk(Option<bytes::Bytes>),
    Failure(StreamFailureKind),
}

pub(super) async fn read_sse_stream(
    req: &StreamCompletionRequest<'_, '_>,
    mut resp: HttpResponse,
    wire_dialect: ProviderDialect,
    state: &mut StreamState,
    #[cfg(any(test, feature = "replay-harness"))] wire_tap: &mut WireExchangeTap<'_>,
    idle_tracker: &mut StreamIdleTracker,
    callbacks: &mut StreamCallbacks<'_>,
) -> BistreResult<StreamOutcome> {
    let mut sse = SseFramer::new();
    let mut raw_response = crate::raw_exchange::RawResponseBuffer::new(
        req.options.raw_request_id,
        req.options.private_requests,
    );
    let mut resume_rx = subscribe_resume_watch();
    let mut epoch = resume_epoch();
    let mut last_byte = Instant::now();
    let mut emitted_tool_calls = state.out.tool_calls.len();
    let cancel_fut = until_cancelled(req.cancel_flag);
    tokio::pin!(cancel_fut);
    loop {
        if req.cancel_flag.is_stopped() {
            state.out.disposition = StreamDisposition::Cancelled;
            break;
        }
        let outcome = tokio::select! {
            biased;
            () = &mut cancel_fut => StreamWaitOutcome::Cancelled,
            () = stalled_across_resume_on(&mut resume_rx, epoch, last_byte) => {
                StreamWaitOutcome::Failure(StreamFailureKind::ResumeStall)
            }
            r = idle_tracker.next_chunk(resp.chunk()) => match r {
                Ok(Ok(chunk)) => StreamWaitOutcome::Chunk(chunk),
                Ok(Err(_)) => StreamWaitOutcome::Failure(StreamFailureKind::StreamIo),
                Err(_) => StreamWaitOutcome::Failure(StreamFailureKind::IdleTimeout),
            },
        };
        let next_chunk = match outcome {
            StreamWaitOutcome::Cancelled => {
                state.out.disposition = StreamDisposition::Cancelled;
                break;
            }
            StreamWaitOutcome::Chunk(chunk) => chunk,
            StreamWaitOutcome::Failure(kind) => {
                if state.can_safely_retry() {
                    let err = err_stream(kind.detail_code());
                    #[cfg(any(test, feature = "replay-harness"))]
                    wire_tap.finish_stream_error(&err, true);
                    return Err(err);
                }
                state.out.disposition = StreamDisposition::Interrupted;
                break;
            }
        };
        let Some(bytes) = next_chunk else {
            break;
        };
        last_byte = Instant::now();
        epoch = resume_epoch();
        raw_response.push(&bytes);
        if req.cancel_flag.is_stopped() {
            state.out.disposition = StreamDisposition::Cancelled;
            break;
        }
        if !process_sse_bytes(
            &bytes,
            wire_dialect,
            &mut sse,
            state,
            #[cfg(any(test, feature = "replay-harness"))]
            wire_tap,
            idle_tracker,
            &mut emitted_tool_calls,
            callbacks,
        )? {
            break;
        }
    }
    finish_sse_stream(
        wire_dialect,
        sse,
        state,
        #[cfg(any(test, feature = "replay-harness"))]
        wire_tap,
        callbacks,
    )
}

fn process_sse_bytes(
    bytes: &[u8],
    wire_dialect: ProviderDialect,
    sse: &mut SseFramer,
    state: &mut StreamState,
    #[cfg(any(test, feature = "replay-harness"))] wire_tap: &mut WireExchangeTap<'_>,
    idle_tracker: &mut StreamIdleTracker,
    emitted_tool_calls: &mut usize,
    callbacks: &mut StreamCallbacks<'_>,
) -> BistreResult<bool> {
    let push_res = sse.push_frames_with(
        bytes,
        |event,
         #[cfg(any(test, feature = "replay-harness"))] id,
         #[cfg(not(any(test, feature = "replay-harness")))] _id,
         data| {
            #[cfg(any(test, feature = "replay-harness"))]
            {
                let frame = crate::sse::SseFrame {
                    event: event.map(str::to_owned),
                    id: id.map(str::to_owned),
                    data: data.to_owned(),
                };
                wire_tap.push_frame(&frame);
            }
            let before = state.semantic_delta_count;
            state.handle_payload_with_event(
                wire_dialect,
                event,
                data,
                &mut callbacks.on_delta,
                &mut callbacks.on_thinking,
            );
            notify_ready_tool_calls(state, emitted_tool_calls, callbacks);
            idle_tracker.observe_frame(state, before);
        },
    );
    if let Err(err) = push_res {
        if state.can_safely_retry() {
            #[cfg(any(test, feature = "replay-harness"))]
            {
                let retryable = err.key == DiagnosticKey::ProviderStreamInterrupted;
                wire_tap.finish_stream_error(&err, retryable);
            }
            return Err(err);
        }
        crate::events::warn_err(
            &err,
            "stream stopped after output; reply kept as interrupted",
        );
        state.out.disposition = StreamDisposition::Interrupted;
        return Ok(false);
    }
    Ok(!state.terminal.is_hard())
}

fn finish_sse_stream(
    wire_dialect: ProviderDialect,
    mut sse: SseFramer,
    state: &mut StreamState,
    #[cfg(any(test, feature = "replay-harness"))] wire_tap: &mut WireExchangeTap<'_>,
    callbacks: &mut StreamCallbacks<'_>,
) -> BistreResult<StreamOutcome> {
    if !state.out.is_cancelled() {
        sse.finish_frames_with(
            |event,
             #[cfg(any(test, feature = "replay-harness"))] id,
             #[cfg(not(any(test, feature = "replay-harness")))] _id,
             data| {
                #[cfg(any(test, feature = "replay-harness"))]
                {
                    let frame = crate::sse::SseFrame {
                        event: event.map(str::to_owned),
                        id: id.map(str::to_owned),
                        data: data.to_owned(),
                    };
                    wire_tap.push_frame(&frame);
                }
                state.handle_payload_with_event(
                    wire_dialect,
                    event,
                    data,
                    &mut callbacks.on_delta,
                    &mut callbacks.on_thinking,
                );
            },
        );
    }
    let tail = state.text_norm.finish();
    if !tail.is_empty() {
        state.out.full_text.push_str(&tail);
        if !state.out.is_cancelled() {
            (callbacks.on_delta)(&tail);
        }
    }
    let finish_res = crate::long_decode::finish_stream(wire_dialect, state);
    #[cfg(any(test, feature = "replay-harness"))]
    wire_tap.finish_outcome(
        state.out.is_cancelled(),
        state.out.is_interrupted(),
        &finish_res,
    );
    finish_res?;
    Ok(std::mem::take(&mut state.out))
}

#[cfg(test)]
#[path = "transport_tests.rs"]
mod tests;
