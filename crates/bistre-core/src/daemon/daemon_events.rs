//! Event-stream subscription and cursor-replaying broadcast forwarding for `bistre-daemon`.

use bistre_protocol::{
    BistreError, BistreResult, DaemonEventFrame, DiagnosticKey, EngineEvent, IPC_PROTOCOL_VERSION,
};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite};
use tokio::sync::{broadcast, watch};

use crate::EngineClient;
use crate::daemon_serve::AttachedApps;
use crate::ipc_client::{IPC_FRAME_TIMEOUT, IPC_HEARTBEAT_INTERVAL, write_ipc_frame};

/// Logged events replayed per request to the engine.
const REPLAY_PAGE: u32 = 200;
/// Most logged events one replay sends; older ones are skipped, since the newest say where
/// runs stand now (the app reloads its chats from storage anyway).
pub(crate) const MAX_REPLAY_EVENTS: u64 = 2_000;

/// Events whose stream is the content itself and that are never logged: they never move the
/// cursor, so they cost no storage read.
const fn is_streamed_only(event: &EngineEvent) -> bool {
    matches!(
        event,
        EngineEvent::DeltaBatch { .. }
            | EngineEvent::ThinkingDelta { .. }
            | EngineEvent::ToolExecutionUpdated { .. }
            | EngineEvent::LiveVoiceAudio { .. }
            | EngineEvent::LiveVoiceTranscript { .. }
    )
}

pub(crate) async fn handle_subscribe_rpc<S>(
    engine: &dyn EngineClient,
    stream: S,
    params: serde_json::Value,
    apps: &AttachedApps,
    shutdown_rx: Option<watch::Receiver<bool>>,
) where
    S: AsyncRead + AsyncWrite + Unpin + Send,
{
    let ended = match serde_json::from_value::<(Option<u64>,)>(params) {
        Ok((after,)) => stream_events(engine, stream, after, apps, shutdown_rx).await,
        Err(_) => Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "rpc_params",
        )),
    };
    if let Err(err) = ended {
        tracing::debug!(key = err.key.as_key(), "event stream ended");
    }
}

/// Streams events to one app: replays what was logged after `after`, says where the live
/// stream starts, then forwards every live event until the app closes the connection.
///
/// Each frame carries the log cursor the app has seen through. It advances only when no
/// event is queued, so a reconnect replays from there; an event logged in the instant between
/// its log write and its broadcast, exactly when the connection drops, can be missed (the app
/// reloads chats and runs from storage, so nothing is lost from history).
async fn stream_events<S>(
    engine: &dyn EngineClient,
    stream: S,
    after: Option<u64>,
    apps: &AttachedApps,
    mut shutdown_rx: Option<watch::Receiver<bool>>,
) -> BistreResult<()>
where
    S: AsyncRead + AsyncWrite + Unpin + Send,
{
    // Subscribe before reading the log, so nothing logged after the read is missed.
    let mut rx = engine.subscribe_events();
    let _attached = apps.attach();
    let (mut reader, mut writer) = tokio::io::split(stream);
    let mut cursor = match after {
        Some(after) => replay(engine, after, &mut writer).await?,
        None => engine.latest_event_cursor().await?,
    };
    send(&mut writer, cursor, None).await?;
    let mut probe = [0_u8; 1];
    let mut heartbeat = tokio::time::interval(IPC_HEARTBEAT_INTERVAL);
    heartbeat.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    // First tick completes immediately; consume it so heartbeats fire every `IPC_HEARTBEAT_INTERVAL`.
    heartbeat.tick().await;
    loop {
        let shutting_down = async {
            match shutdown_rx.as_mut() {
                Some(rx) => {
                    if *rx.borrow() {
                        return;
                    }
                    if rx.changed().await.is_err() {
                        tracing::debug!("shutdown watch channel closed");
                    }
                }
                None => std::future::pending::<()>().await,
            }
        };
        tokio::select! {
            recv = rx.recv() => match recv {
                Ok(event) => {
                    if is_streamed_only(&event) {
                        send(&mut writer, cursor, Some(event)).await?;
                    } else {
                        // R2-E3: advance `cursor` strictly to each delivered event's own log
                        // cursor instead of jumping to `engine.latest_event_cursor()`.
                        let logged = engine.replay_events_after(cursor, REPLAY_PAGE).await?;
                        if logged.is_empty() {
                            send(&mut writer, cursor, Some(event)).await?;
                        } else {
                            let encode_event = |ev: &EngineEvent| match serde_json::to_string(ev) {
                                Ok(s) => Some(s),
                                Err(err) => {
                                    tracing::trace!(
                                        error = %err,
                                        "event serialization skipped for cursor match"
                                    );
                                    None
                                }
                            };
                            let ev_json = encode_event(&event);
                            let mut matched = false;
                            for record in logged {
                                if !matched
                                    && ev_json.is_some()
                                    && encode_event(&record.event) == ev_json
                                {
                                    matched = true;
                                }
                                cursor = record.cursor;
                                send(&mut writer, cursor, Some(record.event)).await?;
                            }
                            if !matched {
                                send(&mut writer, cursor, Some(event)).await?;
                            }
                        }
                    }
                }
                Err(broadcast::error::RecvError::Lagged(skipped)) => {
                    tracing::warn!(skipped, "event stream fell behind; replaying the log");
                    cursor = replay(engine, cursor, &mut writer).await?;
                }
                Err(broadcast::error::RecvError::Closed) => return Ok(()),
            },
            _ = heartbeat.tick() => {
                send(&mut writer, cursor, None).await?;
            }
            () = shutting_down => return Ok(()),
            // The app never writes after its request: any read result means it left.
            _ = reader.read(&mut probe) => return Ok(()),
        }
    }
}

/// Sends the newest [`MAX_REPLAY_EVENTS`] events logged after `after` and returns the cursor
/// reached. Cursors are `AUTOINCREMENT` row ids, so starting at `latest - MAX_REPLAY_EVENTS`
/// skips only the oldest backlog.
async fn replay<W>(engine: &dyn EngineClient, after: u64, writer: &mut W) -> BistreResult<u64>
where
    W: AsyncWrite + Unpin + Send,
{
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
            send(writer, cursor, Some(record.event)).await?;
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
async fn send<W>(writer: &mut W, cursor: u64, event: Option<EngineEvent>) -> BistreResult<()>
where
    W: AsyncWrite + Unpin + Send,
{
    let frame = DaemonEventFrame {
        protocol_version: IPC_PROTOCOL_VERSION,
        cursor,
        event,
    };
    tokio::time::timeout(IPC_FRAME_TIMEOUT, write_ipc_frame(writer, &frame))
        .await
        .map_err(|_| BistreError::with_detail(DiagnosticKey::DaemonUnavailable, "ipc_timeout"))?
}
