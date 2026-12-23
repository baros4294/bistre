//! Event stream coalescing and generation-cancelled pump for `bistre-ffi`.

use bistre_protocol::{EngineEvent, SequencedEngineEvent, StreamChunk};
use serde_json::json;
use tokio::sync::broadcast::error::{RecvError, TryRecvError};

use super::{EventFrame, project_agent_run_json, project_node_json};
use crate::state::{EventReceiver, EventStreamHandle, wait_shutdown, wait_subscriber_cancelled};

pub(crate) async fn pump_event_stream(
    mut stream: EventStreamHandle,
    mut emit: impl FnMut(EventFrame) -> bool,
) {
    let mut pending: Option<(String, String, String)> = None;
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
    pending: &mut Option<(String, String, String)>,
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
        Ok(other) => flush_pending_with(pending, emit) && send_event_with(other, emit),
        Err(RecvError::Lagged(_)) => {
            *pending = None;
            emit(EventFrame::lagged())
        }
        Err(RecvError::Closed) => false,
    }
}

pub(crate) fn flush_pending_with(
    pending: &mut Option<(String, String, String)>,
    emit: &mut impl FnMut(EventFrame) -> bool,
) -> bool {
    if let Some((thread_id, node_id, text_delta)) = pending.take() {
        return emit(EventFrame::delta(thread_id, node_id, text_delta));
    }
    true
}

pub(crate) fn buffer_deltas_with(
    pending: &mut Option<(String, String, String)>,
    thread_id: &str,
    chunks: Vec<StreamChunk>,
    emit: &mut impl FnMut(EventFrame) -> bool,
) -> bool {
    for StreamChunk {
        node_id,
        text_delta,
    } in chunks
    {
        match pending {
            Some((t, n, buf)) if t == thread_id && *n == node_id => buf.push_str(&text_delta),
            Some(_) => {
                if let Some((t, n, buf)) =
                    pending.replace((thread_id.to_owned(), node_id, text_delta))
                    && !emit(EventFrame::delta(t, n, buf))
                {
                    return false;
                }
            }
            None => *pending = Some((thread_id.to_owned(), node_id, text_delta)),
        }
    }
    true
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
        other => match serde_json::to_value(&other) {
            Ok(mut val) => {
                if let Some(node) = val.get_mut("node") {
                    project_node_json(node);
                }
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
        },
    }
}

fn send_event_with(
    sequenced: SequencedEngineEvent,
    emit: &mut impl FnMut(EventFrame) -> bool,
) -> bool {
    encode_event_frame(sequenced).is_none_or(emit)
}
