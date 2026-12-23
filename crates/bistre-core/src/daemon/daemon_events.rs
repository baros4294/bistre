//! Event streaming, replay, and live-log deduplication for `bistre-daemon`.

use bistre_protocol::{
    BistreError, BistreResult, DaemonEventFrame, DiagnosticKey, EngineEvent, IPC_PROTOCOL_VERSION,
};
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

/// Events that may be persisted to `engine_events_log` via `emit_logged` or storage commits.
/// All other variants are streamed-only and never advance the log cursor.
const fn may_be_persisted(event: &EngineEvent) -> bool {
    matches!(
        event,
        EngineEvent::RunStarted { .. }
            | EngineEvent::RunFinished { .. }
            | EngineEvent::RunStateChanged { .. }
            | EngineEvent::ToolApprovalRequested { .. }
            | EngineEvent::SteeringQueueChanged { .. }
            | EngineEvent::NodeCommitted { .. }
            | EngineEvent::DiagnosticRaised { .. }
            | EngineEvent::GoalUpdated { .. }
    )
}

pub(crate) async fn handle_subscribe_rpc<S: AsyncRead + AsyncWrite + Unpin + Send>(
    engine: &dyn EngineClient,
    stream: S,
    params: serde_json::Value,
    apps: &AttachedApps,
    shutdown_rx: Option<watch::Receiver<bool>>,
) {
    let ended = match serde_json::from_value::<(Option<u64>,)>(params) {
        Ok((after,)) => stream_events(engine, stream, after, apps, shutdown_rx).await,
        Err(_) => Err(crate::tool_spill::err_invalid("rpc_params")),
    };
    if let Err(err) = ended {
        tracing::debug!(key = err.key.as_key(), "event stream ended");
    }
}

/// Delivers one live non-streamed-only event alongside any persisted log rows after `cursor`,
/// matching `event.without_content()` against persisted records so content-bearing events are
/// sent once with intact live content instead of a blank-content replay copy plus a duplicate.
async fn deliver_live_logged_event<W: AsyncWrite + Unpin + Send>(
    engine: &dyn EngineClient,
    writer: &mut W,
    daemon_epoch: u64,
    cursor: &mut u64,
    event: EngineEvent,
) -> BistreResult<()> {
    if engine.latest_event_cursor().await? <= *cursor {
        return send(writer, daemon_epoch, *cursor, Some(event)).await;
    }
    let logged = engine.replay_events_after(*cursor, REPLAY_PAGE).await?;
    let stripped = event.without_content();
    let mut live_event = Some(event);
    for record in logged {
        *cursor = record.cursor;
        if live_event.is_some() && record.event.without_content() == stripped {
            send(writer, daemon_epoch, *cursor, live_event.take()).await?;
        } else if !matches!(record.event, EngineEvent::Unknown) {
            send(writer, daemon_epoch, *cursor, Some(record.event)).await?;
        }
    }
    if let Some(unmatched) = live_event {
        send(writer, daemon_epoch, *cursor, Some(unmatched)).await?;
    }
    Ok(())
}

/// Streams events to one app: replays what was logged after `after`, says where the live
/// stream starts, then forwards every live event until the app closes the connection.
///
/// Each frame carries the log cursor the app has seen through. It advances only when no
/// event is queued, so a reconnect replays from there; an event logged in the instant between
/// its log write and its broadcast, exactly when the connection drops, can be missed (the app
/// reloads chats and runs from storage, so nothing is lost from history).
async fn stream_events<S: AsyncRead + AsyncWrite + Unpin + Send>(
    engine: &dyn EngineClient,
    stream: S,
    after: Option<u64>,
    apps: &AttachedApps,
    mut shutdown_rx: Option<watch::Receiver<bool>>,
) -> BistreResult<()> {
    // Subscribe before reading the log, so nothing logged after the read is missed.
    let mut rx = engine.subscribe_events();
    let _attached = apps.attach();
    let daemon_epoch = apps.daemon_epoch();
    let (mut reader, mut writer) = tokio::io::split(stream);
    let mut cursor = match after {
        Some(after) => replay(engine, after, daemon_epoch, &mut writer).await?,
        None => engine.latest_event_cursor().await?,
    };
    send(&mut writer, daemon_epoch, cursor, None).await?;
    let mut probe = [0_u8; 1];
    let mut heartbeat = tokio::time::interval(IPC_HEARTBEAT_INTERVAL);
    heartbeat.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    // First tick completes immediately; consume it so heartbeats fire every `IPC_HEARTBEAT_INTERVAL`.
    heartbeat.tick().await;
    loop {
        tokio::select! {
            recv = rx.recv() => match recv {
                Ok(event) if !may_be_persisted(&event) => {
                    send(&mut writer, daemon_epoch, cursor, Some(event)).await?;
                }
                Ok(event) => {
                    deliver_live_logged_event(engine, &mut writer, daemon_epoch, &mut cursor, event)
                        .await?;
                }
                Err(broadcast::error::RecvError::Lagged(skipped)) => {
                    tracing::warn!(skipped, "event stream fell behind; replaying the log");
                    cursor = replay(engine, cursor, daemon_epoch, &mut writer).await?;
                }
                Err(broadcast::error::RecvError::Closed) => return Ok(()),
            },
            _ = heartbeat.tick() => send(&mut writer, daemon_epoch, cursor, None).await?,
            () = wait_shutdown_signal(&mut shutdown_rx) => return Ok(()),
            // The app never writes after its request: any read result means it left.
            _ = reader.read(&mut probe) => return Ok(()),
        }
    }
}

/// Sends the newest [`MAX_REPLAY_EVENTS`] events logged after `after` and returns the cursor
/// reached. Cursors are `AUTOINCREMENT` row ids, so starting at `latest - MAX_REPLAY_EVENTS`
/// skips only the oldest backlog.
async fn replay<W: AsyncWrite + Unpin + Send>(
    engine: &dyn EngineClient,
    after: u64,
    daemon_epoch: u64,
    writer: &mut W,
) -> BistreResult<u64> {
    let latest = engine.latest_event_cursor().await?;
    let mut cursor = after.max(latest.saturating_sub(MAX_REPLAY_EVENTS));
    if cursor > after {
        tracing::warn!(
            skipped = cursor - after,
            "replay backlog over the cap; skipping the oldest logged events"
        );
    }
    let mut sent = 0_u64;
    loop {
        let page = engine.replay_events_after(cursor, REPLAY_PAGE).await?;
        let full = page.len() >= REPLAY_PAGE as usize;
        for record in page {
            cursor = record.cursor;
            if !matches!(record.event, EngineEvent::Unknown) {
                send(writer, daemon_epoch, cursor, Some(record.event)).await?;
            }
            sent = sent.saturating_add(1);
        }
        if !full {
            return Ok(cursor);
        }
        // Events logged while the replay runs can keep pages full; stop at the cap and let the
        // live stream carry on from the latest cursor.
        if sent >= MAX_REPLAY_EVENTS {
            tracing::warn!(sent, "replay cap reached while events kept arriving");
            return engine.latest_event_cursor().await;
        }
    }
}

/// Writes one frame, giving up after [`IPC_FRAME_TIMEOUT`] so an app that stopped reading
/// cannot hold the stream.
async fn send<W: AsyncWrite + Unpin + Send>(
    writer: &mut W,
    daemon_epoch: u64,
    cursor: u64,
    event: Option<EngineEvent>,
) -> BistreResult<()> {
    let frame = DaemonEventFrame {
        protocol_version: IPC_PROTOCOL_VERSION,
        daemon_epoch,
        cursor,
        event,
    };
    tokio::time::timeout(IPC_FRAME_TIMEOUT, write_ipc_frame(writer, &frame))
        .await
        .map_err(|_| BistreError::with_detail(DiagnosticKey::DaemonUnavailable, "ipc_timeout"))?
}
