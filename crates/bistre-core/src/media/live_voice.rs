//! Live voice sessions over a TLS `WebSocket` with incremental streaming playback, barge-in,
//! 16 kHz -> 24 kHz `OpenAI` Realtime resampling, GA event handling, task-abort teardown, and
//! Wallet Shield usage settlement (`D3-2`).

use std::{
    collections::HashMap,
    sync::{Arc, Mutex},
    time::Duration,
};

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, EngineEvent, ProviderDialect, lock_or_recover,
};
use tokio::{
    io::{AsyncRead, AsyncWrite},
    net::TcpStream,
    sync::{broadcast, mpsc},
    task::JoinHandle,
};
use uuid::Uuid;

#[cfg(not(test))]
use super::live_voice_codec::LiveStreamState;
#[cfg(windows)]
use super::live_voice_codec::build_live_audio_payload;
#[cfg(test)]
pub(crate) use super::live_voice_codec::{LiveStreamState, STREAM_CHUNK_PCM_BYTES};
use super::live_voice_codec::{build_live_setup_frame, process_inbound_ws_msg, send_live_outbound};
pub(crate) use super::live_voice_ws::{LiveOutbound, LiveVoiceSessionConfig};
use super::live_voice_ws::{WsReaderMsg, run_ws_reader, write_ws_frame, ws_handshake};
use super::media_gen_http::key_attempt_slots;
use super::stt_billing::LiveVoiceBilling;
use crate::voice::{
    LIVE_VOICE_CHANNEL_CAP, LiveTarget, live_ws_target_with_auth, voice_or_default,
};
use crate::{credentials::is_key_failover_status, events::emit};

/// Upper bound for TCP connect, TLS handshake, and `WebSocket` HTTP upgrade.
const LIVE_CONNECT_TIMEOUT: Duration = Duration::from_secs(15);
/// Idle deadline for a silent `WebSocket` so half-open sockets never leak tasks.
const LIVE_IDLE_TIMEOUT: Duration = Duration::from_mins(3);
/// Bounded reader-to-driver `WebSocket` frame queue capacity.
const WS_INBOUND_QUEUE_CAP: usize = 64;

struct ActiveLiveSession {
    tx: mpsc::Sender<LiveOutbound>,
    handle: JoinHandle<()>,
}

/// Manages active bidirectional Live Voice `WebSocket` sessions with bounded channels and
/// deterministic task-abort cleanup on stop or drop.
#[derive(Default)]
pub(crate) struct LiveVoiceManager {
    sessions: Mutex<HashMap<String, ActiveLiveSession>>,
}

impl std::fmt::Debug for LiveVoiceManager {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let count = lock_or_recover(&self.sessions, "live_voice_sessions").len();
        f.debug_struct("LiveVoiceManager")
            .field("active_sessions", &count)
            .finish()
    }
}

impl Drop for LiveVoiceManager {
    fn drop(&mut self) {
        self.stop_all();
    }
}

impl LiveVoiceManager {
    pub(crate) fn new() -> Self {
        Self::default()
    }

    pub(crate) fn start_session(
        self: &Arc<Self>,
        mut cfg: LiveVoiceSessionConfig,
        events_tx: broadcast::Sender<EngineEvent>,
    ) -> BistreResult<String> {
        let clean_model = cfg.model.trim().to_owned();
        if clean_model.is_empty() {
            return Err(BistreError::new(DiagnosticKey::ProviderModelRequired));
        }
        cfg.model = clean_model;
        let session_id = format!("live_{}", Uuid::now_v7());
        if let Some(billing) = cfg.billing.as_mut() {
            billing.set_session_id(&session_id);
        }
        let (tx, rx) = mpsc::channel::<LiveOutbound>(LIVE_VOICE_CHANNEL_CAP);
        let mgr = Arc::clone(self);
        let sid = session_id.clone();
        let mut sessions = lock_or_recover(&self.sessions, "live_voice_sessions");
        let handle = crate::task_spawn::spawn_erased(async move {
            emit_live_state(&events_tx, &sid, "connecting", None);
            let res = run_live_voice_ws(&sid, cfg, rx, &events_tx).await;
            lock_or_recover(&mgr.sessions, "live_voice_sessions").remove(&sid);
            match res {
                Ok(()) => emit_live_state(&events_tx, &sid, "closed", None),
                Err(err) => emit_live_state(&events_tx, &sid, "error", Some(err.to_string())),
            }
        });
        sessions.insert(session_id.clone(), ActiveLiveSession { tx, handle });
        drop(sessions);
        Ok(session_id)
    }

    pub(crate) fn send_pcm_chunk(&self, session_id: &str, pcm_base64: String) -> BistreResult<()> {
        let tx = lock_or_recover(&self.sessions, "live_voice_sessions")
            .get(session_id)
            .map(|s| s.tx.clone())
            .ok_or_else(|| crate::tool_spill::err_invalid("live_no_session"))?;
        if tx.try_send(LiveOutbound::PcmChunk(pcm_base64)).is_err() {
            tracing::debug!(
                session_id,
                "dropping live voice mic chunk due to backpressure"
            );
        }
        Ok(())
    }

    fn close_session(sid: &str, active: &ActiveLiveSession) {
        if active.tx.try_send(LiveOutbound::Close).is_err() {
            tracing::debug!(session_id = %sid, "live voice session already closed");
        }
        active.handle.abort();
    }

    /// Stops and aborts one live voice session immediately so its task never leaks.
    pub(crate) fn stop_session(&self, session_id: &str) {
        if let Some(active) =
            lock_or_recover(&self.sessions, "live_voice_sessions").remove(session_id)
        {
            Self::close_session(session_id, &active);
        }
    }

    /// Stops and aborts all active live voice sessions cleanly.
    pub(crate) fn stop_all(&self) {
        let all: Vec<_> = lock_or_recover(&self.sessions, "live_voice_sessions")
            .drain()
            .collect();
        for (sid, active) in all {
            Self::close_session(&sid, &active);
        }
    }
}

fn handshake_failover_status(err: &BistreError) -> bool {
    err.detail_code
        .as_deref()
        .and_then(|d| d.strip_prefix("ws_http_"))
        .and_then(|s| crate::ok_opt(s.parse::<u16>()))
        .is_some_and(is_key_failover_status)
}

pub(crate) async fn run_live_voice_ws(
    session_id: &str,
    mut cfg: LiveVoiceSessionConfig,
    mut rx: mpsc::Receiver<LiveOutbound>,
    events_tx: &broadcast::Sender<EngineEvent>,
) -> BistreResult<()> {
    let slots: Vec<Option<String>> = key_attempt_slots(&cfg.keys, &cfg.provider.base_url)?
        .into_iter()
        .map(|s| s.map(str::to_owned))
        .collect();
    let voice = voice_or_default(cfg.provider.dialect, &cfg.voice).to_owned();
    let mut last_err = BistreError::new(DiagnosticKey::ProviderNotConfigured);
    for (idx, key_opt) in slots.iter().enumerate() {
        let api_key = key_opt.as_deref().unwrap_or("");
        let target = live_ws_target_with_auth(
            cfg.provider.dialect,
            &cfg.provider.base_url,
            &cfg.model,
            api_key,
            cfg.auth_mode,
            &cfg.extra_headers,
            cfg.allow_insecure_http,
        )?;
        let res =
            connect_and_drive(session_id, &target, &mut cfg, &voice, &mut rx, events_tx).await;
        match res {
            Ok(()) => return Ok(()),
            Err(err) if handshake_failover_status(&err) && idx + 1 < slots.len() => {
                tracing::debug!(
                    attempt = idx + 1,
                    "live voice key failover after HTTP auth/rate"
                );
                last_err = err;
            }
            Err(err) => return Err(err),
        }
    }
    Err(last_err)
}

async fn connect_and_drive(
    session_id: &str,
    target: &LiveTarget,
    cfg: &mut LiveVoiceSessionConfig,
    voice: &str,
    rx: &mut mpsc::Receiver<LiveOutbound>,
    events_tx: &broadcast::Sender<EngineEvent>,
) -> BistreResult<()> {
    let tcp = tokio::time::timeout(
        LIVE_CONNECT_TIMEOUT,
        TcpStream::connect((target.host.as_str(), target.port)),
    )
    .await
    .map_err(|_| crate::tool_spill::err_provider("live_tcp_timeout"))?
    .map_err(|_| crate::tool_spill::err_provider("live_tcp"))?;

    macro_rules! drive {
        ($stream:expr) => {
            drive_ws_protocol(
                $stream,
                target,
                session_id,
                cfg.provider.dialect,
                &cfg.model,
                voice,
                &cfg.system_prompt,
                rx,
                events_tx,
                cfg.billing.as_mut(),
            )
            .await
        };
    }

    if target.is_tls {
        #[cfg(windows)]
        {
            let ws = crate::http_clients::connect_winhttp_ws(target, LIVE_CONNECT_TIMEOUT).await?;
            drive_winhttp_ws_protocol(
                ws,
                session_id,
                cfg.provider.dialect,
                &cfg.model,
                voice,
                &cfg.system_prompt,
                rx,
                events_tx,
                cfg.billing.as_mut(),
            )
            .await
        }
        #[cfg(not(windows))]
        {
            drop(tcp);
            let stream = crate::http_clients::connect_tls_stream(
                &target.host,
                target.port,
                LIVE_CONNECT_TIMEOUT,
            )
            .await?;
            drive!(stream)
        }
    } else {
        drive!(tcp)
    }
}

#[cfg(windows)]
#[expect(
    clippy::too_many_arguments,
    reason = "Matches drive_ws_protocol_erased explicit protocol parameters."
)]
async fn drive_winhttp_ws_protocol(
    ws: crate::http_clients::WinHttpWsSession,
    session_id: &str,
    dialect: ProviderDialect,
    model: &str,
    voice: &str,
    system_prompt: &str,
    rx: &mut mpsc::Receiver<LiveOutbound>,
    events_tx: &broadcast::Sender<EngineEvent>,
    mut billing: Option<&mut LiveVoiceBilling>,
) -> BistreResult<()> {
    let setup_frame = build_live_setup_frame(dialect, model, voice, system_prompt)?;
    ws.send_text(setup_frame).await?;
    if let Some(b) = billing.as_mut() {
        b.mark_connected();
    }
    emit_live_state(events_tx, session_id, "listening", None);
    let (inbound_tx, mut inbound_rx) = mpsc::channel::<WsReaderMsg>(WS_INBOUND_QUEUE_CAP);
    let reader_task = ws.spawn_reader(inbound_tx);
    let mut state = LiveStreamState::default();
    let mut idle_deadline = tokio::time::Instant::now() + LIVE_IDLE_TIMEOUT;
    let mut sink = tokio::io::sink();

    let result = loop {
        tokio::select! {
            inbound = inbound_rx.recv() => {
                idle_deadline = tokio::time::Instant::now() + LIVE_IDLE_TIMEOUT;
                if let Some(done) = process_inbound_ws_msg(
                    inbound,
                    &mut sink,
                    session_id,
                    dialect,
                    &mut state,
                    events_tx,
                    billing.as_deref_mut(),
                ).await {
                    break done;
                }
            }
            outbound = rx.recv() => {
                idle_deadline = tokio::time::Instant::now() + LIVE_IDLE_TIMEOUT;
                match outbound.unwrap_or(LiveOutbound::Close) {
                    LiveOutbound::PcmChunk(b64) => {
                        let (payload, raw_len) = build_live_audio_payload(dialect, &b64)?;
                        if let Some(b) = billing.as_deref_mut() {
                            b.record_input_pcm(raw_len);
                        }
                        if let Err(err) = ws.send_text(payload).await {
                            break Err(err);
                        }
                    }
                    LiveOutbound::Close => {
                        if let Err(err) = ws.send_close().await {
                            tracing::debug!(error = ?err, "winhttp live voice close failed");
                        }
                        break Ok(());
                    }
                }
            }
            () = tokio::time::sleep_until(idle_deadline) => {
                tracing::debug!(session_id, "live voice session idle timeout reached");
                break Ok(());
            }
        }
        if let Some(b) = billing.as_deref()
            && let Err(err) = b.check_daily_ceiling()
        {
            break Err(err);
        }
    };
    reader_task.abort();
    if let Some(b) = billing {
        b.settle_if_connected();
    }
    result
}

trait LiveTransport: AsyncRead + AsyncWrite + Unpin + Send {}
impl<T: AsyncRead + AsyncWrite + Unpin + Send> LiveTransport for T {}

#[expect(
    clippy::too_many_arguments,
    reason = "Explicit protocol parameters avoid shared mutable session state."
)]
pub(crate) async fn drive_ws_protocol<S>(
    stream: S,
    target: &LiveTarget,
    session_id: &str,
    dialect: ProviderDialect,
    model: &str,
    voice: &str,
    system_prompt: &str,
    rx: &mut mpsc::Receiver<LiveOutbound>,
    events_tx: &broadcast::Sender<EngineEvent>,
    billing: Option<&mut LiveVoiceBilling>,
) -> BistreResult<()>
where
    S: AsyncRead + AsyncWrite + Unpin + Send + 'static,
{
    drive_ws_protocol_erased(
        Box::new(stream),
        target,
        session_id,
        dialect,
        model,
        voice,
        system_prompt,
        rx,
        events_tx,
        billing,
    )
    .await
}

#[expect(
    clippy::too_many_arguments,
    reason = "Explicit protocol parameters avoid shared mutable session state."
)]
async fn drive_ws_protocol_erased(
    mut stream: Box<dyn LiveTransport>,
    target: &LiveTarget,
    session_id: &str,
    dialect: ProviderDialect,
    model: &str,
    voice: &str,
    system_prompt: &str,
    rx: &mut mpsc::Receiver<LiveOutbound>,
    events_tx: &broadcast::Sender<EngineEvent>,
    mut billing: Option<&mut LiveVoiceBilling>,
) -> BistreResult<()> {
    tokio::time::timeout(
        LIVE_CONNECT_TIMEOUT,
        ws_handshake(
            &mut stream,
            &target.host,
            &target.path_and_query,
            &target.headers,
        ),
    )
    .await
    .map_err(|_| crate::tool_spill::err_provider("ws_handshake_timeout"))??;
    let setup_frame = build_live_setup_frame(dialect, model, voice, system_prompt)?;
    write_ws_frame(&mut stream, 0x1, setup_frame.as_bytes()).await?;
    if let Some(b) = billing.as_mut() {
        b.mark_connected();
    }
    emit_live_state(events_tx, session_id, "listening", None);

    let (reader, mut writer) = tokio::io::split(stream);
    let (inbound_tx, mut inbound_rx) = mpsc::channel::<WsReaderMsg>(WS_INBOUND_QUEUE_CAP);
    let reader_task = crate::task_spawn::spawn_erased(run_ws_reader(reader, inbound_tx));
    let mut state = LiveStreamState::default();
    let mut idle_deadline = tokio::time::Instant::now() + LIVE_IDLE_TIMEOUT;

    let result = loop {
        tokio::select! {
            inbound = inbound_rx.recv() => {
                idle_deadline = tokio::time::Instant::now() + LIVE_IDLE_TIMEOUT;
                if let Some(done) = process_inbound_ws_msg(
                    inbound,
                    &mut writer,
                    session_id,
                    dialect,
                    &mut state,
                    events_tx,
                    billing.as_deref_mut(),
                ).await {
                    break done;
                }
            }
            outbound = rx.recv() => {
                idle_deadline = tokio::time::Instant::now() + LIVE_IDLE_TIMEOUT;
                let msg = outbound.unwrap_or(LiveOutbound::Close);
                match send_live_outbound(&mut writer, dialect, msg, billing.as_deref_mut()).await {
                    Ok(true) => {}
                    Ok(false) => break Ok(()),
                    Err(err) => break Err(err),
                }
            }
            () = tokio::time::sleep_until(idle_deadline) => {
                tracing::debug!(session_id, "live voice session idle timeout reached");
                break Ok(());
            }
        }
        if let Some(b) = billing.as_deref()
            && let Err(err) = b.check_daily_ceiling()
        {
            break Err(err);
        }
    };
    reader_task.abort();
    if let Some(b) = billing {
        b.settle_if_connected();
    }
    result
}

pub(super) fn emit_live_state(
    events_tx: &broadcast::Sender<EngineEvent>,
    session_id: &str,
    state: &str,
    detail: Option<String>,
) {
    emit(
        events_tx,
        EngineEvent::LiveVoiceState {
            session_id: session_id.to_owned(),
            state: state.to_owned(),
            detail,
        },
    );
}
