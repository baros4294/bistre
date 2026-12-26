//! Event stream coalescing and generation-cancelled pump for `bistre-ffi`.

use bistre_protocol::{EngineEvent, MAX_COALESCED_CHUNK_BYTES, SequencedEngineEvent, StreamChunk};
use serde_json::json;
use tokio::sync::broadcast::error::{RecvError, TryRecvError};

use super::event_bin::try_encode_hot_event_bin;
use super::{EventFrame, project_agent_run_json};
use crate::state::{EventReceiver, EventStreamHandle, wait_shutdown, wait_subscriber_cancelled};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum PendingDeltaKind {
    Text,
    Thinking,
}

/// Coalesced in-flight streaming delta (either visible text or thinking tokens) waiting to flush
/// across the FFI boundary.
#[derive(Debug)]
pub(crate) struct PendingStreamDelta {
    kind: PendingDeltaKind,
    thread_id: String,
    node_id: String,
    buf: String,
}

impl PendingStreamDelta {
    fn into_frame(self) -> EventFrame {
        match self.kind {
            PendingDeltaKind::Text => EventFrame::delta(self.thread_id, self.node_id, self.buf),
            PendingDeltaKind::Thinking => {
                EventFrame::thinking(self.thread_id, self.node_id, self.buf)
            }
        }
    }
}

pub(crate) async fn pump_event_stream(
    mut stream: EventStreamHandle,
    mut emit: impl FnMut(EventFrame) -> bool,
) {
    let mut pending: Option<PendingStreamDelta> = None;
    loop {
        let next = tokio::select! {
            biased;
            () = wait_shutdown(&mut stream.shutdown_rx) => break,
            () = wait_subscriber_cancelled(&mut stream.cancel_rx, stream.generation) => break,
            item = stream.rx.recv() => item,
        };
        if !dispatch_stream_item(next, &mut stream.rx, &mut pending, &mut emit) {
            break;
        }
    }
}

fn dispatch_stream_item(
    next: Result<SequencedEngineEvent, RecvError>,
    rx: &mut EventReceiver,
    pending: &mut Option<PendingStreamDelta>,
    emit: &mut impl FnMut(EventFrame) -> bool,
) -> bool {
    match next {
        Ok(SequencedEngineEvent {
            event: EngineEvent::DeltaBatch { thread_id, chunks },
            ..
        }) => {
            if !buffer_deltas_with(pending, &thread_id, chunks, emit) {
                return false;
            }
            drain_pending_burst(rx, pending, emit)
        }
        Ok(SequencedEngineEvent {
            event:
                EngineEvent::ThinkingDelta {
                    thread_id,
                    node_id,
                    delta,
                },
            ..
        }) => {
            if !buffer_thinking_with(pending, &thread_id, node_id, delta, emit) {
                return false;
            }
            drain_pending_burst(rx, pending, emit)
        }
        Ok(other) => flush_pending_with(pending, emit) && send_event_with(other, emit),
        Err(RecvError::Lagged(_)) => {
            *pending = None;
            emit(EventFrame::lagged())
        }
        Err(RecvError::Closed) => false,
    }
}

fn drain_pending_burst(
    rx: &mut EventReceiver,
    pending: &mut Option<PendingStreamDelta>,
    emit: &mut impl FnMut(EventFrame) -> bool,
) -> bool {
    let mut trailing = None;
    let mut lagged = false;
    loop {
        match rx.try_recv() {
            Ok(SequencedEngineEvent {
                event: EngineEvent::DeltaBatch { thread_id, chunks },
                ..
            }) => {
                if !buffer_deltas_with(pending, &thread_id, chunks, emit) {
                    return false;
                }
            }
            Ok(SequencedEngineEvent {
                event:
                    EngineEvent::ThinkingDelta {
                        thread_id,
                        node_id,
                        delta,
                    },
                ..
            }) => {
                if !buffer_thinking_with(pending, &thread_id, node_id, delta, emit) {
                    return false;
                }
            }
            Ok(other) => {
                trailing = Some(other);
                break;
            }
            Err(TryRecvError::Lagged(_)) => {
                lagged = true;
                break;
            }
            Err(TryRecvError::Empty | TryRecvError::Closed) => break,
        }
    }
    if lagged {
        *pending = None;
        return emit(EventFrame::lagged());
    }
    if !flush_pending_with(pending, emit) {
        return false;
    }
    trailing.is_none_or(|other| send_event_with(other, emit))
}

pub(crate) fn flush_pending_with(
    pending: &mut Option<PendingStreamDelta>,
    emit: &mut impl FnMut(EventFrame) -> bool,
) -> bool {
    if let Some(delta) = pending.take() {
        return emit(delta.into_frame());
    }
    true
}

fn buffer_single_delta(
    pending: &mut Option<PendingStreamDelta>,
    kind: PendingDeltaKind,
    thread_id: &str,
    node_id: String,
    delta: String,
    emit: &mut impl FnMut(EventFrame) -> bool,
) -> bool {
    match pending {
        Some(slot)
            if slot.kind == kind
                && slot.thread_id == thread_id
                && slot.node_id == node_id
                && slot.buf.len().saturating_add(delta.len()) <= MAX_COALESCED_CHUNK_BYTES =>
        {
            slot.buf.push_str(&delta);
        }
        Some(_) => {
            if let Some(prev) = pending.replace(PendingStreamDelta {
                kind,
                thread_id: thread_id.to_owned(),
                node_id,
                buf: delta,
            }) && !emit(prev.into_frame())
            {
                return false;
            }
        }
        None => {
            *pending = Some(PendingStreamDelta {
                kind,
                thread_id: thread_id.to_owned(),
                node_id,
                buf: delta,
            });
        }
    }
    true
}

pub(crate) fn buffer_deltas_with(
    pending: &mut Option<PendingStreamDelta>,
    thread_id: &str,
    chunks: Vec<StreamChunk>,
    emit: &mut impl FnMut(EventFrame) -> bool,
) -> bool {
    for StreamChunk {
        node_id,
        text_delta,
    } in chunks
    {
        if !buffer_single_delta(
            pending,
            PendingDeltaKind::Text,
            thread_id,
            node_id,
            text_delta,
            emit,
        ) {
            return false;
        }
    }
    true
}

pub(crate) fn buffer_thinking_with(
    pending: &mut Option<PendingStreamDelta>,
    thread_id: &str,
    node_id: String,
    delta: String,
    emit: &mut impl FnMut(EventFrame) -> bool,
) -> bool {
    buffer_single_delta(
        pending,
        PendingDeltaKind::Thinking,
        thread_id,
        node_id,
        delta,
        emit,
    )
}

pub(crate) fn encode_event_frame(sequenced: SequencedEngineEvent) -> Option<EventFrame> {
    let SequencedEngineEvent {
        daemon_epoch,
        event_seq,
        event,
    } = sequenced;
    match event {
        EngineEvent::ThinkingDelta {
            thread_id,
            node_id,
            delta,
        } => Some(EventFrame::thinking(thread_id, node_id, delta)),
        other => {
            if let Some(encoded) = try_encode_hot_event_bin(&other, event_seq, daemon_epoch) {
                return match encoded {
                    Ok(bytes) => Some(EventFrame::binary(bytes)),
                    Err(err) => {
                        tracing::warn!(%err, "binary engine event encoding failed");
                        None
                    }
                };
            }
            match bistre_protocol::to_json_value(&other) {
                Ok(mut val) => {
                    if let Some(run) = val.get_mut("run") {
                        project_agent_run_json(run);
                    }
                    if let Some(obj) = val.as_object_mut() {
                        if let Some(seq) = event_seq {
                            obj.insert("event_seq".to_owned(), json!(seq));
                        }
                        if let Some(epoch) = daemon_epoch {
                            obj.insert("daemon_epoch".to_owned(), json!(epoch));
                        }
                    }
                    Some(EventFrame::json(val.to_string()))
                }
                Err(err) => {
                    tracing::warn!(%err, "engine event serialization failed");
                    None
                }
            }
        }
    }
}

fn send_event_with(
    sequenced: SequencedEngineEvent,
    emit: &mut impl FnMut(EventFrame) -> bool,
) -> bool {
    encode_event_frame(sequenced).is_none_or(emit)
}
