//! Event streaming, replay, and live-log deduplication for `bistre-daemon`.

use bistre_protocol::{
    BistreError, BistreResult, DaemonEventFrame, DiagnosticKey, EngineEvent, EventStreamCursor,
    IPC_PROTOCOL_VERSION, RawDaemonEventFrame, StreamingEventRing, shrink_scratch_if_idle,
};
use serde_json::value::RawValue;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite};
use tokio::sync::{broadcast, watch};

use super::daemon_serve::{AttachedApps, wait_shutdown_signal};
use bistre_core::{BroadcastEvent, EngineClient, EngineEventReceiver};
use bistre_ipc_client::client::{
    IPC_FRAME_TIMEOUT, IPC_HEARTBEAT_INTERVAL, IpcFrameBatchWriter, write_ipc_frame_with_buf,
};
use bistre_runtime::BoxFuture;

/// Logged events replayed per request to the engine.
const REPLAY_PAGE: u32 = 200;
/// Most logged events one replay sends; older ones are skipped, since the newest say where
/// runs stand now (the app reloads its chats from storage anyway).
pub const MAX_REPLAY_EVENTS: u64 = 2_000;
/// Bounded per-subscriber streaming ring slot cap for coalescing live delta bursts.
const STREAM_RING_SLOTS: usize = 256;
/// Bounded per-subscriber streaming ring byte cap (`2 MiB`).
const STREAM_RING_BYTES: usize = 2 * 1024 * 1024;
/// Maximum queued broadcast events drained into one burst before flushing to the socket.
const MAX_BURST_DRAIN: usize = 64;

pub(crate) async fn handle_subscribe_rpc<S: AsyncRead + AsyncWrite + Unpin + Send>(
    engine: &dyn EngineClient,
    stream: S,
    params: &RawValue,
    apps: &AttachedApps,
    shutdown_rx: Option<watch::Receiver<bool>>,
) {
    let ended = match EventStreamCursor::decode_subscribe_params(params) {
        Ok(after) => stream_events(&engine, stream, after, apps, shutdown_rx).await,
        Err(err) => Err(err),
    };
    if let Err(err) = ended {
        tracing::debug!(key = err.key.as_key(), "event stream ended");
    }
}

trait EventStreamSource: Send + Sync {
    fn latest_event_cursor(&self) -> BoxFuture<'_, BistreResult<EventStreamCursor>>;
    fn replay_events_after(
        &self,
        after_cursor: u64,
        limit: u32,
    ) -> BoxFuture<'_, BistreResult<Vec<bistre_protocol::CursorEventRecord>>>;
    fn subscribe_events(&self) -> EngineEventReceiver;
}

impl EventStreamSource for &dyn EngineClient {
    fn latest_event_cursor(&self) -> BoxFuture<'_, BistreResult<EventStreamCursor>> {
        (*self).latest_event_cursor()
    }

    fn replay_events_after(
        &self,
        after_cursor: u64,
        limit: u32,
    ) -> BoxFuture<'_, BistreResult<Vec<bistre_protocol::CursorEventRecord>>> {
        (*self).replay_events_after(after_cursor, limit)
    }

    fn subscribe_events(&self) -> EngineEventReceiver {
        (*self).subscribe_events()
    }
}

async fn active_cursor<E: EventStreamSource + ?Sized>(
    engine: &E,
    epoch: u64,
) -> BistreResult<EventStreamCursor> {
    Ok(engine.latest_event_cursor().await?.with_daemon_epoch(epoch))
}

/// Delivers one live non-streamed-only event using its persisted cursor metadata when available.
///
/// On the steady-state no-gap path (`event_cursor == Some(state.cursor + 1)` in the same epoch),
/// advances `state.cursor` and writes the live frame directly with zero `replay_events_after`
/// calls. Only when a cursor gap or epoch reset exists does it replay missed rows, matching the
/// live content-bearing event by integer `record.cursor == event_cursor` and flushing the replay
/// page in one batched IPC write.
async fn deliver_live_logged_event<E: EventStreamSource + ?Sized, W: AsyncWrite + Unpin + Send>(
    engine: &E,
    writer: &mut W,
    base_epoch: u64,
    state: &mut EventStreamCursor,
    envelope: BroadcastEvent,
    scratch: &mut Vec<u8>,
) -> BistreResult<()> {
    let (event, event_cursor) = envelope.into_parts();
    let latest = active_cursor(engine, base_epoch).await?;
    if !state.needs_reset(latest)
        && let Some(cursor) = event_cursor
    {
        if cursor == state.cursor.saturating_add(1) {
            state.cursor = cursor;
            return send(writer, *state, Some(event), scratch).await;
        }
        if cursor <= state.cursor {
            return Ok(());
        }
    }
    if state.reconcile_live(latest, MAX_REPLAY_EVENTS) {
        return send(writer, *state, Some(event), scratch).await;
    }
    let mut live_event = Some(event);
    let mut replayed = 0_u64;
    loop {
        let logged = engine
            .replay_events_after(state.cursor, REPLAY_PAGE)
            .await?;
        let full_page = logged.len() >= REPLAY_PAGE as usize;
        let mut batch = IpcFrameBatchWriter::new(scratch);
        for record in logged {
            state.cursor = record.cursor;
            if event_cursor == Some(record.cursor) {
                if let Some(ev) = live_event.take() {
                    let frame = DaemonEventFrame::from_cursor(*state, Some(ev));
                    batch.push_frame(writer, &frame).await?;
                }
            } else if record
                .event_kind()
                .is_some_and(|kind| EngineEvent::is_known_kind(&kind))
            {
                let frame = RawDaemonEventFrame {
                    protocol_version: IPC_PROTOCOL_VERSION,
                    daemon_epoch: state.epoch,
                    cursor: state.cursor,
                    event: Some(record.event.as_ref()),
                };
                batch.push_frame(writer, &frame).await?;
            }
            replayed = replayed.saturating_add(1);
        }
        let reached_target =
            live_event.is_none() || event_cursor.is_some_and(|target| state.cursor >= target);
        if !full_page || reached_target || replayed >= MAX_REPLAY_EVENTS {
            if let Some(unmatched) = live_event.take() {
                if let Some(target) = event_cursor
                    && target > state.cursor
                {
                    state.cursor = target;
                }
                let frame = DaemonEventFrame::from_cursor(*state, Some(unmatched));
                batch.push_frame(writer, &frame).await?;
            }
            batch.flush(writer).await?;
            break;
        }
        batch.flush(writer).await?;
    }
    Ok(())
}

async fn flush_streaming_ring<W: AsyncWrite + Unpin + Send>(
    ring: &mut StreamingEventRing,
    writer: &mut W,
    state: EventStreamCursor,
    scratch: &mut Vec<u8>,
) -> BistreResult<()> {
    let mut batch = IpcFrameBatchWriter::new(scratch);
    while let Some(event) = ring.pop_front() {
        let frame = DaemonEventFrame::from_cursor(state, Some(event));
        batch.push_frame(writer, &frame).await?;
    }
    batch.flush(writer).await
}

fn push_to_ring(ring: &mut StreamingEventRing, event: EngineEvent) {
    if let bistre_protocol::RingPushOutcome::EvictedStreamed(evicted) = ring.push(event) {
        tracing::debug!(
            evicted,
            "streaming event ring evicted oldest delta under backpressure"
        );
    }
}

async fn handle_live_burst<E: EventStreamSource + ?Sized, W: AsyncWrite + Unpin + Send>(
    engine: &E,
    rx: &mut EngineEventReceiver,
    ring: &mut StreamingEventRing,
    writer: &mut W,
    base_epoch: u64,
    state: &mut EventStreamCursor,
    first: EngineEvent,
    scratch: &mut Vec<u8>,
) -> BistreResult<()> {
    let mut deferred_durable = None;
    let mut lagged = false;
    push_to_ring(ring, first);
    for _ in 0..MAX_BURST_DRAIN {
        match rx.try_recv_envelope() {
            Ok(ev)
                if !ev.event().may_be_persisted()
                    && !matches!(ev.event(), EngineEvent::EventStreamRestored) =>
            {
                push_to_ring(ring, ev.into_event());
            }
            Ok(ev) => {
                deferred_durable = Some(ev);
                break;
            }
            Err(broadcast::error::TryRecvError::Lagged(skipped)) => {
                tracing::warn!(skipped, "event stream fell behind during burst; replaying");
                lagged = true;
                break;
            }
            Err(broadcast::error::TryRecvError::Empty | broadcast::error::TryRecvError::Closed) => {
                break;
            }
        }
    }
    flush_streaming_ring(ring, writer, *state, scratch).await?;
    if lagged {
        *state = replay(engine, *state, base_epoch, writer, scratch).await?;
    }
    match deferred_durable {
        Some(ev) if matches!(ev.event(), EngineEvent::EventStreamRestored) => {
            *state = active_cursor(engine, base_epoch).await?;
            send(
                writer,
                *state,
                Some(EngineEvent::EventStreamRestored),
                scratch,
            )
            .await?;
        }
        Some(ev) => {
            deliver_live_logged_event(engine, writer, base_epoch, state, ev, scratch).await?;
        }
        None => {}
    }
    Ok(())
}

/// Streams events to one app: replays what was logged after `after`, says where the live
/// stream starts, then forwards every live event until the app closes the connection.
async fn stream_events<E: EventStreamSource + ?Sized, S: AsyncRead + AsyncWrite + Unpin + Send>(
    engine: &E,
    stream: S,
    after: Option<EventStreamCursor>,
    apps: &AttachedApps,
    mut shutdown_rx: Option<watch::Receiver<bool>>,
) -> BistreResult<()> {
    let mut rx = engine.subscribe_events();
    let _attached = apps.attach();
    let base_epoch = apps.daemon_epoch();
    let (mut reader, mut writer) = tokio::io::split(stream);
    let mut scratch = Vec::new();
    let mut ring = StreamingEventRing::new(STREAM_RING_SLOTS, STREAM_RING_BYTES);
    let mut state = match after {
        Some(after) => replay(engine, after, base_epoch, &mut writer, &mut scratch).await?,
        None => active_cursor(engine, base_epoch).await?,
    };
    send(&mut writer, state, None, &mut scratch).await?;
    let mut probe = [0_u8; 1];
    let mut heartbeat = tokio::time::interval(IPC_HEARTBEAT_INTERVAL);
    heartbeat.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    heartbeat.tick().await;
    loop {
        tokio::select! {
            recv = rx.recv_envelope() => match recv {
                Ok(envelope) if matches!(envelope.event(), EngineEvent::EventStreamRestored) => {
                    state = active_cursor(engine, base_epoch).await?;
                    send(&mut writer, state, Some(EngineEvent::EventStreamRestored), &mut scratch).await?;
                }
                Ok(envelope) if !envelope.event().may_be_persisted() => {
                    handle_live_burst(
                        engine,
                        &mut rx,
                        &mut ring,
                        &mut writer,
                        base_epoch,
                        &mut state,
                        envelope.into_event(),
                        &mut scratch,
                    ).await?;
                }
                Ok(envelope) => {
                    deliver_live_logged_event(
                        engine,
                        &mut writer,
                        base_epoch,
                        &mut state,
                        envelope,
                        &mut scratch,
                    )
                    .await?;
                }
                Err(broadcast::error::RecvError::Lagged(skipped)) => {
                    tracing::warn!(skipped, "event stream fell behind; replaying the log");
                    state = replay(engine, state, base_epoch, &mut writer, &mut scratch).await?;
                }
                Err(broadcast::error::RecvError::Closed) => return Ok(()),
            },
            _ = heartbeat.tick() => {
                ring.shrink_if_idle();
                shrink_scratch_if_idle(&mut scratch);
                send(&mut writer, state, None, &mut scratch).await?;
            }
            () = wait_shutdown_signal(&mut shutdown_rx) => return Ok(()),
            _ = reader.read(&mut probe) => return Ok(()),
        }
    }
}

/// Sends the newest [`MAX_REPLAY_EVENTS`] events logged after `after` and returns the cursor
/// reached. Resets to `0` (bounded by `MAX_REPLAY_EVENTS`) when the epoch changes or
/// `latest < after`.
async fn replay<E: EventStreamSource + ?Sized, W: AsyncWrite + Unpin + Send>(
    engine: &E,
    after: EventStreamCursor,
    base_epoch: u64,
    writer: &mut W,
    scratch: &mut Vec<u8>,
) -> BistreResult<EventStreamCursor> {
    let latest = active_cursor(engine, base_epoch).await?;
    let (mut state, skipped) = after.replay_plan(latest, MAX_REPLAY_EVENTS);
    if let Some(skipped) = skipped {
        tracing::warn!(
            skipped,
            "replay backlog over cap; skipping oldest logged events"
        );
    }
    let mut sent = 0_u64;
    loop {
        let page = engine
            .replay_events_after(state.cursor, REPLAY_PAGE)
            .await?;
        let full = page.len() >= REPLAY_PAGE as usize;
        let mut batch = IpcFrameBatchWriter::new(scratch);
        for record in page {
            state.cursor = record.cursor;
            if record
                .event_kind()
                .is_some_and(|kind| EngineEvent::is_known_kind(&kind))
            {
                let frame = RawDaemonEventFrame {
                    protocol_version: IPC_PROTOCOL_VERSION,
                    daemon_epoch: state.epoch,
                    cursor: state.cursor,
                    event: Some(record.event.as_ref()),
                };
                batch.push_frame(writer, &frame).await?;
            }
            sent = sent.saturating_add(1);
        }
        batch.flush(writer).await?;
        if !full {
            return Ok(state);
        }
        if sent >= MAX_REPLAY_EVENTS {
            tracing::warn!(sent, "replay cap reached while events kept arriving");
            return active_cursor(engine, base_epoch).await;
        }
    }
}

/// Writes one frame reusing `scratch`, giving up after [`IPC_FRAME_TIMEOUT`] so an app that
/// stopped reading cannot hold the stream.
async fn send<W: AsyncWrite + Unpin + Send>(
    writer: &mut W,
    state: EventStreamCursor,
    event: Option<EngineEvent>,
    scratch: &mut Vec<u8>,
) -> BistreResult<()> {
    let frame = DaemonEventFrame::from_cursor(state, event);
    tokio::time::timeout(
        IPC_FRAME_TIMEOUT,
        write_ipc_frame_with_buf(writer, &frame, scratch),
    )
    .await
    .map_err(|_| BistreError::with_detail(DiagnosticKey::DaemonUnavailable, "ipc_timeout"))?
}

#[cfg(test)]
#[path = "daemon_events_tests.rs"]
mod tests;
