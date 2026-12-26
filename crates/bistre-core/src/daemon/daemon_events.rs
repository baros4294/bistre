//! Event streaming, replay, and live-log deduplication for `bistre-daemon`.

use bistre_protocol::{
    BistreError, BistreResult, DaemonEventFrame, DiagnosticKey, EngineEvent, EventStreamCursor,
    IPC_PROTOCOL_VERSION,
};
use serde::Serialize;
use serde_json::value::RawValue;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite};
use tokio::sync::{broadcast, watch};

use super::daemon_serve::{AttachedApps, wait_shutdown_signal};
use crate::EngineClient;
use crate::ipc_client::{IPC_FRAME_TIMEOUT, IPC_HEARTBEAT_INTERVAL, write_ipc_frame};

/// Logged events replayed per request to the engine.
const REPLAY_PAGE: u32 = 200;
/// Most logged events one replay sends; older ones are skipped, since the newest say where
/// runs stand now (the app reloads its chats from storage anyway).
pub(crate) const MAX_REPLAY_EVENTS: u64 = 2_000;

pub(crate) async fn handle_subscribe_rpc<S: AsyncRead + AsyncWrite + Unpin + Send>(
    engine: &dyn EngineClient,
    stream: S,
    params: &RawValue,
    apps: &AttachedApps,
    shutdown_rx: Option<watch::Receiver<bool>>,
) {
    let ended = match EventStreamCursor::decode_subscribe_params(params) {
        Ok(after) => stream_events(engine, stream, after, apps, shutdown_rx).await,
        Err(err) => Err(err),
    };
    if let Err(err) = ended {
        tracing::debug!(key = err.key.as_key(), "event stream ended");
    }
}

async fn active_cursor(engine: &dyn EngineClient, epoch: u64) -> BistreResult<EventStreamCursor> {
    Ok(engine.latest_event_cursor().await?.with_daemon_epoch(epoch))
}

/// Delivers one live non-streamed-only event alongside any persisted log rows after `state`,
/// matching `event.without_content()` against persisted records so content-bearing events are
/// sent once with intact live content instead of a blank-content replay copy plus a duplicate.
async fn deliver_live_logged_event<W: AsyncWrite + Unpin + Send>(
    engine: &dyn EngineClient,
    writer: &mut W,
    base_epoch: u64,
    state: &mut EventStreamCursor,
    event: EngineEvent,
) -> BistreResult<()> {
    if state.reconcile_live(active_cursor(engine, base_epoch).await?, MAX_REPLAY_EVENTS) {
        return send(writer, *state, Some(event)).await;
    }
    let logged = engine
        .replay_events_after(state.cursor, REPLAY_PAGE)
        .await?;
    let full_json = serde_json::to_string(&event)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "event_serialize"))?;
    let stripped_json = serde_json::to_string(&event.without_content())
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "event_serialize"))?;
    let mut live_event = Some(event);
    for record in logged {
        state.cursor = record.cursor;
        let raw_str = record.event.get();
        if live_event.is_some() && (raw_str == full_json || raw_str == stripped_json) {
            send(writer, *state, live_event.take()).await?;
        } else if record
            .event_kind()
            .is_some_and(|kind| EngineEvent::is_known_kind(&kind))
        {
            send_raw(writer, *state, Some(record.event.as_ref())).await?;
        }
    }
    if let Some(unmatched) = live_event {
        send(writer, *state, Some(unmatched)).await?;
    }
    Ok(())
}

/// Streams events to one app: replays what was logged after `after`, says where the live
/// stream starts, then forwards every live event until the app closes the connection.
async fn stream_events<S: AsyncRead + AsyncWrite + Unpin + Send>(
    engine: &dyn EngineClient,
    stream: S,
    after: Option<EventStreamCursor>,
    apps: &AttachedApps,
    mut shutdown_rx: Option<watch::Receiver<bool>>,
) -> BistreResult<()> {
    let mut rx = engine.subscribe_events();
    let _attached = apps.attach();
    let base_epoch = apps.daemon_epoch();
    let (mut reader, mut writer) = tokio::io::split(stream);
    let mut state = match after {
        Some(after) => replay(engine, after, base_epoch, &mut writer).await?,
        None => active_cursor(engine, base_epoch).await?,
    };
    send(&mut writer, state, None).await?;
    let mut probe = [0_u8; 1];
    let mut heartbeat = tokio::time::interval(IPC_HEARTBEAT_INTERVAL);
    heartbeat.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    heartbeat.tick().await;
    loop {
        tokio::select! {
            recv = rx.recv() => match recv {
                Ok(EngineEvent::EventStreamRestored) => {
                    state = active_cursor(engine, base_epoch).await?;
                    send(&mut writer, state, Some(EngineEvent::EventStreamRestored)).await?;
                }
                Ok(event) if !event.may_be_persisted() => {
                    send(&mut writer, state, Some(event)).await?;
                }
                Ok(event) => {
                    deliver_live_logged_event(engine, &mut writer, base_epoch, &mut state, event)
                        .await?;
                }
                Err(broadcast::error::RecvError::Lagged(skipped)) => {
                    tracing::warn!(skipped, "event stream fell behind; replaying the log");
                    state = replay(engine, state, base_epoch, &mut writer).await?;
                }
                Err(broadcast::error::RecvError::Closed) => return Ok(()),
            },
            _ = heartbeat.tick() => send(&mut writer, state, None).await?,
            () = wait_shutdown_signal(&mut shutdown_rx) => return Ok(()),
            _ = reader.read(&mut probe) => return Ok(()),
        }
    }
}

/// Sends the newest [`MAX_REPLAY_EVENTS`] events logged after `after` and returns the cursor
/// reached. Resets to `0` (bounded by `MAX_REPLAY_EVENTS`) when the epoch changes or
/// `latest < after`.
async fn replay<W: AsyncWrite + Unpin + Send>(
    engine: &dyn EngineClient,
    after: EventStreamCursor,
    base_epoch: u64,
    writer: &mut W,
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
        for record in page {
            state.cursor = record.cursor;
            if record
                .event_kind()
                .is_some_and(|kind| EngineEvent::is_known_kind(&kind))
            {
                send_raw(writer, state, Some(record.event.as_ref())).await?;
            }
            sent = sent.saturating_add(1);
        }
        if !full {
            return Ok(state);
        }
        if sent >= MAX_REPLAY_EVENTS {
            tracing::warn!(sent, "replay cap reached while events kept arriving");
            return active_cursor(engine, base_epoch).await;
        }
    }
}

#[derive(Serialize)]
struct RawDaemonEventFrame<'a> {
    protocol_version: u32,
    daemon_epoch: u64,
    cursor: u64,
    event: Option<&'a RawValue>,
}

/// Writes one frame, giving up after [`IPC_FRAME_TIMEOUT`] so an app that stopped reading
/// cannot hold the stream.
async fn send<W: AsyncWrite + Unpin + Send>(
    writer: &mut W,
    state: EventStreamCursor,
    event: Option<EngineEvent>,
) -> BistreResult<()> {
    let frame = DaemonEventFrame::from_cursor(state, event);
    tokio::time::timeout(IPC_FRAME_TIMEOUT, write_ipc_frame(writer, &frame))
        .await
        .map_err(|_| BistreError::with_detail(DiagnosticKey::DaemonUnavailable, "ipc_timeout"))?
}

async fn send_raw<W: AsyncWrite + Unpin + Send>(
    writer: &mut W,
    state: EventStreamCursor,
    event: Option<&RawValue>,
) -> BistreResult<()> {
    let frame = RawDaemonEventFrame {
        protocol_version: IPC_PROTOCOL_VERSION,
        daemon_epoch: state.epoch,
        cursor: state.cursor,
        event,
    };
    tokio::time::timeout(IPC_FRAME_TIMEOUT, write_ipc_frame(writer, &frame))
        .await
        .map_err(|_| BistreError::with_detail(DiagnosticKey::DaemonUnavailable, "ipc_timeout"))?
}
