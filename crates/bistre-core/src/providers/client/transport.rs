//! SSE chunk reading, idle/resume stall handling, frame decoding, and stream finalization.

use std::sync::atomic::Ordering;
use std::time::Instant;

use bistre_protocol::{BistreResult, DiagnosticKey, ProviderDialect};

use super::lifecycle::{resume_epoch, stalled_across_resume, until_cancelled};
use super::stream::StreamCompletionRequest;
use crate::http_clients::HttpResponse;
use crate::providers::idle_timeout::StreamIdleTracker;
use crate::run_machine::wire_tap::WireExchangeTap;
use crate::sse::SseFramer;
use crate::tool_spill::err_stream;
use crate::wire_stream::{StreamOutcome, StreamState};

pub(super) struct StreamCallbacks<'a> {
    pub(super) on_delta: &'a mut (dyn FnMut(&str) + Send),
    pub(super) on_thinking: &'a mut (dyn FnMut(&str) + Send),
}

fn can_retry_stream(state: &StreamState) -> bool {
    crate::error_policy::may_retry_stream(&state.out.full_text, state.out.tool_calls.len())
        && state.out.thinking_text.is_empty()
        && !state.has_media()
}

pub(super) async fn read_sse_stream(
    req: &StreamCompletionRequest<'_, '_>,
    mut resp: HttpResponse,
    wire_dialect: ProviderDialect,
    state: &mut StreamState,
    wire_tap: &mut WireExchangeTap<'_>,
    idle_tracker: &mut StreamIdleTracker,
    callbacks: &mut StreamCallbacks<'_>,
) -> BistreResult<StreamOutcome> {
    let mut sse = SseFramer::new();
    let mut epoch = resume_epoch();
    let mut last_byte = Instant::now();
    loop {
        if req.cancel_flag.load(Ordering::SeqCst) {
            state.out.cancelled = true;
            break;
        }
        let waited = tokio::select! {
            biased;
            () = until_cancelled(req.cancel_flag) => None,
            () = stalled_across_resume(epoch, last_byte) => Some(Ok(Err(None))),
            r = idle_tracker.next_chunk(resp.chunk()) => Some(r.map(|c| c.map_err(Some))),
        };
        let Some(waited) = waited else {
            state.out.cancelled = true;
            break;
        };
        let next_chunk = match waited {
            Ok(Ok(chunk)) => chunk,
            failure => {
                let detail = match failure {
                    Err(_) => "idle_timeout",
                    Ok(Err(None)) => "resume_stall",
                    _ => "stream_io",
                };
                if can_retry_stream(state) {
                    let err = err_stream(detail);
                    wire_tap.finish_stream_error(&err, true);
                    return Err(err);
                }
                state.out.interrupted = true;
                break;
            }
        };
        let Some(bytes) = next_chunk else {
            break;
        };
        last_byte = Instant::now();
        epoch = resume_epoch();
        if let Some(id) = req.options.raw_request_id {
            crate::raw_exchange::append_response_if_allowed(
                id,
                &bytes,
                req.options.private_requests,
            );
        }
        if req.cancel_flag.load(Ordering::SeqCst) {
            state.out.cancelled = true;
            break;
        }
        if !process_sse_bytes(
            &bytes,
            wire_dialect,
            &mut sse,
            state,
            wire_tap,
            idle_tracker,
            callbacks,
        )? {
            break;
        }
    }
    finish_sse_stream(wire_dialect, sse, state, wire_tap, callbacks)
}

fn process_sse_bytes(
    bytes: &[u8],
    wire_dialect: ProviderDialect,
    sse: &mut SseFramer,
    state: &mut StreamState,
    wire_tap: &mut WireExchangeTap<'_>,
    idle_tracker: &mut StreamIdleTracker,
    callbacks: &mut StreamCallbacks<'_>,
) -> BistreResult<bool> {
    let frames = match sse.push_frames(bytes) {
        Ok(frames) => frames,
        Err(err) => {
            if can_retry_stream(state) {
                let retryable = err.key == DiagnosticKey::ProviderStreamInterrupted;
                wire_tap.finish_stream_error(&err, retryable);
                return Err(err);
            }
            crate::events::warn_err(
                &err,
                "stream stopped after output; reply kept as interrupted",
            );
            state.out.interrupted = true;
            return Ok(false);
        }
    };
    for frame in frames {
        wire_tap.push_frame(&frame);
        let before = state.semantic_delta_count;
        state.handle_frame(
            wire_dialect,
            &frame,
            &mut callbacks.on_delta,
            &mut callbacks.on_thinking,
        );
        idle_tracker.observe_frame(state, before);
    }
    Ok(!state.terminal.is_hard())
}

fn finish_sse_stream(
    wire_dialect: ProviderDialect,
    mut sse: SseFramer,
    state: &mut StreamState,
    wire_tap: &mut WireExchangeTap<'_>,
    callbacks: &mut StreamCallbacks<'_>,
) -> BistreResult<StreamOutcome> {
    for frame in sse.finish_frames() {
        wire_tap.push_frame(&frame);
        state.handle_frame(
            wire_dialect,
            &frame,
            &mut callbacks.on_delta,
            &mut callbacks.on_thinking,
        );
    }
    let tail = state.text_norm.finish();
    if !tail.is_empty() {
        state.out.full_text.push_str(&tail);
        (callbacks.on_delta)(&tail);
    }
    let finish_res = crate::long_decode::finish_stream(wire_dialect, state);
    wire_tap.finish_outcome(state.out.cancelled, state.out.interrupted, &finish_res);
    finish_res?;
    Ok(std::mem::take(&mut state.out))
}
