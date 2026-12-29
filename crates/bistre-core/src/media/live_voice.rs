//! Live voice sessions over a TLS `WebSocket` with incremental streaming playback, barge-in,
//! 16 kHz -> 24 kHz `OpenAI` Realtime resampling, GA event handling, RAII reader teardown, and
//! Wallet Shield usage settlement (`D3-2`).

use std::{
    collections::HashMap,
    future::Future,
    pin::Pin,
    sync::{Arc, Mutex},
    time::Duration,
};

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, EngineEvent, ProviderDialect, lock_or_recover,
};
use tokio::{
    sync::{broadcast, mpsc, watch},
    task::{AbortHandle, JoinHandle},
};
use uuid::Uuid;

#[cfg(not(test))]
use super::live_voice_codec::LiveStreamState;
use super::live_voice_codec::{
    InboundAction, build_live_audio_payload, build_live_setup_frame, process_inbound_ws_msg,
};
#[cfg(test)]
pub(crate) use super::live_voice_codec::{LiveStreamState, STREAM_CHUNK_PCM_BYTES};
use super::live_voice_ws::WsReaderMsg;
#[cfg(any(not(windows), feature = "desktop-host"))]
use super::live_voice_ws::{
    LiveByteReader, LiveByteStream, LiveByteWriter, run_ws_reader, write_ws_frame, ws_handshake,
};
pub(crate) use super::live_voice_ws::{LiveOutbound, LiveVoiceSessionConfig};
#[cfg(any(not(windows), feature = "desktop-host"))]
use super::live_voice_ws_codec::WS_CLOSE_NORMAL_PAYLOAD;
use super::live_voice_ws_codec::format_live_voice_error;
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
/// Bounded graceful teardown window before falling back to aborting the driver task.
const LIVE_CLOSE_TIMEOUT: Duration = Duration::from_secs(2);
/// Bounded reader-to-driver `WebSocket` frame queue capacity.
const WS_INBOUND_QUEUE_CAP: usize = 64;

/// Boxed future returned by [`LiveFrameTransport`] outbound frame operations.
pub(crate) type TransportFut<'a> = Pin<Box<dyn Future<Output = BistreResult<()>> + Send + 'a>>;

/// Unified WebSocket frame transport shared by RFC 6455 split streams and `WinHTTP`.
pub(crate) trait LiveFrameTransport: Send {
    fn spawn_reader(&mut self, tx: mpsc::Sender<WsReaderMsg>) -> Option<AbortHandle>;
    fn send_text(&mut self, text: String) -> TransportFut<'_>;
    fn send_pong(&mut self, payload: Vec<u8>) -> TransportFut<'_>;
    fn send_close(&mut self) -> TransportFut<'_>;
}

/// Immutable protocol parameters for one connected live voice session.
pub(crate) struct LiveSessionParams<'a> {
    pub(crate) session_id: &'a str,
    pub(crate) dialect: ProviderDialect,
    pub(crate) model: &'a str,
    pub(crate) voice: &'a str,
    pub(crate) system_prompt: &'a str,
}

/// RAII drop guard that aborts the spawned WebSocket reader task on every exit path.
struct AbortOnDrop(Option<AbortHandle>);

impl Drop for AbortOnDrop {
    fn drop(&mut self) {
        if let Some(handle) = self.0.take() {
            handle.abort();
        }
    }
}

#[cfg(any(not(windows), feature = "desktop-host"))]
struct Rfc6455Transport {
    reader: Option<LiveByteReader>,
    writer: LiveByteWriter,
}

#[cfg(any(not(windows), feature = "desktop-host"))]
impl LiveFrameTransport for Rfc6455Transport {
    fn spawn_reader(&mut self, tx: mpsc::Sender<WsReaderMsg>) -> Option<AbortHandle> {
        let reader = self.reader.take()?;
        Some(crate::task_spawn::spawn_erased(run_ws_reader(reader, tx)).abort_handle())
    }

    fn send_text(&mut self, text: String) -> TransportFut<'_> {
        Box::pin(async move { write_ws_frame(&mut self.writer, 0x1, text.as_bytes()).await })
    }

    fn send_pong(&mut self, payload: Vec<u8>) -> TransportFut<'_> {
        Box::pin(async move { write_ws_frame(&mut self.writer, 0xA, &payload).await })
    }

    fn send_close(&mut self) -> TransportFut<'_> {
        Box::pin(
            async move { write_ws_frame(&mut self.writer, 0x8, &WS_CLOSE_NORMAL_PAYLOAD).await },
        )
    }
}

struct ActiveLiveSession {
    tx: mpsc::Sender<LiveOutbound>,
    close_tx: watch::Sender<bool>,
    handle: JoinHandle<()>,
}

/// Manages active bidirectional Live Voice `WebSocket` sessions with bounded channels and
/// deterministic graceful-close + RAII teardown on stop or drop.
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
        let (close_tx, close_rx) = watch::channel(false);
        let mgr = Arc::clone(self);
        let sid = session_id.clone();
        let mut sessions = lock_or_recover(&self.sessions, "live_voice_sessions");
        let handle = crate::task_spawn::spawn_erased(async move {
            emit_live_state(&events_tx, &sid, "connecting", None);
            let res = run_live_voice_ws(&sid, cfg, rx, close_rx, &events_tx).await;
            lock_or_recover(&mgr.sessions, "live_voice_sessions").remove(&sid);
            match res {
                Ok(()) => emit_live_state(&events_tx, &sid, "closed", None),
                Err(err) => {
                    let formatted = format_live_voice_error(&err);
                    emit_live_state(&events_tx, &sid, "error", Some(formatted));
                }
            }
        });
        sessions.insert(
            session_id.clone(),
            ActiveLiveSession {
                tx,
                close_tx,
                handle,
            },
        );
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

    fn close_session(sid: &str, active: ActiveLiveSession) {
        if active.close_tx.send(true).is_err() {
            tracing::debug!(session_id = %sid, "live voice session already closed");
        }
        let Ok(rt) = tokio::runtime::Handle::try_current() else {
            active.handle.abort();
            return;
        };
        let sid = sid.to_owned();
        drop(crate::task_spawn::spawn_on_erased(&rt, async move {
            let mut handle = active.handle;
            if tokio::time::timeout(LIVE_CLOSE_TIMEOUT, &mut handle)
                .await
                .is_err()
            {
                tracing::debug!(session_id = %sid, "live voice close timed out; aborting task");
                handle.abort();
            }
        }));
    }

    /// Signals graceful close on one live voice session with a bounded abort fallback.
    pub(crate) fn stop_session(&self, session_id: &str) {
        if let Some(active) =
            lock_or_recover(&self.sessions, "live_voice_sessions").remove(session_id)
        {
            Self::close_session(session_id, active);
        }
    }

    /// Signals graceful close on all active live voice sessions with a bounded abort fallback.
    pub(crate) fn stop_all(&self) {
        let all: Vec<_> = lock_or_recover(&self.sessions, "live_voice_sessions")
            .drain()
            .collect();
        for (sid, active) in all {
            Self::close_session(&sid, active);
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
    mut close_rx: watch::Receiver<bool>,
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
        let res = tokio::select! {
            biased;
            () = wait_for_close(&mut close_rx) => return Ok(()),
            connected = connect_transport(&target) => match connected {
                Ok(transport) => {
                    let params = LiveSessionParams {
                        session_id,
                        dialect: cfg.provider.dialect,
                        model: &cfg.model,
                        voice: &voice,
                        system_prompt: &cfg.system_prompt,
                    };
                    drive_live_protocol(
                        transport,
                        &params,
                        &mut rx,
                        &mut close_rx,
                        events_tx,
                        cfg.billing.as_mut(),
                    )
                    .await
                }
                Err(err) => Err(err),
            },
        };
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

#[cfg(all(windows, not(feature = "desktop-host")))]
async fn connect_transport(target: &LiveTarget) -> BistreResult<Box<dyn LiveFrameTransport>> {
    if target.is_tls {
        let ws = crate::http_clients::connect_winhttp_ws(target, LIVE_CONNECT_TIMEOUT).await?;
        return Ok(Box::new(ws));
    }
    Err(crate::tool_spill::err_invalid(
        "live_insecure_ws_unsupported",
    ))
}

#[cfg(any(not(windows), feature = "desktop-host"))]
async fn connect_transport(target: &LiveTarget) -> BistreResult<Box<dyn LiveFrameTransport>> {
    let mut stream: LiveByteStream = if target.is_tls {
        #[cfg(windows)]
        {
            let ws = crate::http_clients::connect_winhttp_ws(target, LIVE_CONNECT_TIMEOUT).await?;
            return Ok(Box::new(ws));
        }
        #[cfg(target_os = "android")]
        {
            crate::http_clients::connect_tls_stream(&target.host, target.port, LIVE_CONNECT_TIMEOUT)
                .await?
        }
        #[cfg(all(not(windows), not(target_os = "android")))]
        {
            LiveByteStream::from_async_io(
                crate::http_clients::connect_tls_stream(
                    &target.host,
                    target.port,
                    LIVE_CONNECT_TIMEOUT,
                )
                .await?,
            )
        }
    } else {
        #[cfg(feature = "desktop-host")]
        {
            let tcp = tokio::time::timeout(
                LIVE_CONNECT_TIMEOUT,
                tokio::net::TcpStream::connect((target.host.as_str(), target.port)),
            )
            .await
            .map_err(|_| crate::tool_spill::err_provider("live_tcp_timeout"))?
            .map_err(|_| crate::tool_spill::err_provider("live_tcp"))?;
            LiveByteStream::from_async_io(tcp)
        }
        #[cfg(not(feature = "desktop-host"))]
        {
            return Err(crate::tool_spill::err_invalid(
                "live_insecure_ws_unsupported",
            ));
        }
    };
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
    let (reader, writer) = stream.into_split();
    Ok(Box::new(Rfc6455Transport {
        reader: Some(reader),
        writer,
    }))
}

async fn wait_for_close(close_rx: &mut watch::Receiver<bool>) {
    if *close_rx.borrow() {
        return;
    }
    if close_rx.wait_for(|&closed| closed).await.is_err() {
        tracing::debug!("live voice close channel closed");
    }
}

async fn send_close_gracefully(transport: &mut dyn LiveFrameTransport, session_id: &str) {
    if let Err(err) = transport.send_close().await {
        tracing::debug!(session_id, error = ?err, "live voice close frame failed");
    }
}

async fn finish_local_close(
    transport: &mut dyn LiveFrameTransport,
    state: &mut LiveStreamState,
    session_id: &str,
    events_tx: &broadcast::Sender<EngineEvent>,
) {
    state.on_barge_in(session_id, false, events_tx);
    send_close_gracefully(transport, session_id).await;
}

async fn dispatch_inbound_action(
    transport: &mut dyn LiveFrameTransport,
    action: InboundAction,
) -> Option<BistreResult<()>> {
    match action {
        InboundAction::Continue => None,
        InboundAction::SendText(text) => transport.send_text(text).await.err().map(Err),
        InboundAction::SendPong(payload) => transport.send_pong(payload).await.err().map(Err),
        InboundAction::Finish(res) => Some(res),
    }
}

async fn dispatch_outbound_msg(
    transport: &mut dyn LiveFrameTransport,
    params: &LiveSessionParams<'_>,
    msg: LiveOutbound,
    state: &mut LiveStreamState,
    events_tx: &broadcast::Sender<EngineEvent>,
    billing: Option<&mut LiveVoiceBilling>,
) -> BistreResult<bool> {
    match msg {
        LiveOutbound::PcmChunk(b64) => {
            let (payload, raw_len) = build_live_audio_payload(params.dialect, &b64)?;
            if let Some(b) = billing {
                b.record_input_pcm(raw_len);
            }
            transport.send_text(payload).await?;
            Ok(true)
        }
        LiveOutbound::Close => {
            finish_local_close(transport, state, params.session_id, events_tx).await;
            Ok(false)
        }
    }
}

/// Unified live voice protocol loop serving both RFC 6455 and `WinHTTP` transports.
pub(crate) async fn drive_live_protocol(
    mut transport: Box<dyn LiveFrameTransport>,
    params: &LiveSessionParams<'_>,
    rx: &mut mpsc::Receiver<LiveOutbound>,
    close_rx: &mut watch::Receiver<bool>,
    events_tx: &broadcast::Sender<EngineEvent>,
    mut billing: Option<&mut LiveVoiceBilling>,
) -> BistreResult<()> {
    let setup_frame = build_live_setup_frame(
        params.dialect,
        params.model,
        params.voice,
        params.system_prompt,
    )?;
    transport.send_text(setup_frame).await?;
    if let Some(b) = billing.as_mut() {
        b.mark_connected();
    }
    emit_live_state(events_tx, params.session_id, "listening", None);

    let (inbound_tx, mut inbound_rx) = mpsc::channel::<WsReaderMsg>(WS_INBOUND_QUEUE_CAP);
    let reader_guard = AbortOnDrop(transport.spawn_reader(inbound_tx));
    let mut state = LiveStreamState::default();
    let mut idle_deadline = tokio::time::Instant::now() + LIVE_IDLE_TIMEOUT;

    let result = loop {
        if *close_rx.borrow() {
            finish_local_close(&mut *transport, &mut state, params.session_id, events_tx).await;
            break Ok(());
        }
        tokio::select! {
            () = wait_for_close(close_rx) => {
                finish_local_close(&mut *transport, &mut state, params.session_id, events_tx).await;
                break Ok(());
            }
            inbound = inbound_rx.recv() => {
                idle_deadline = tokio::time::Instant::now() + LIVE_IDLE_TIMEOUT;
                let action = process_inbound_ws_msg(
                    inbound,
                    params.session_id,
                    params.dialect,
                    &mut state,
                    events_tx,
                    billing.as_deref_mut(),
                );
                if let Some(done) = dispatch_inbound_action(&mut *transport, action).await {
                    break done;
                }
            }
            outbound = rx.recv() => {
                idle_deadline = tokio::time::Instant::now() + LIVE_IDLE_TIMEOUT;
                let msg = outbound.unwrap_or(LiveOutbound::Close);
                match dispatch_outbound_msg(
                    &mut *transport,
                    params,
                    msg,
                    &mut state,
                    events_tx,
                    billing.as_deref_mut(),
                ).await {
                    Ok(true) => {}
                    Ok(false) => break Ok(()),
                    Err(err) => break Err(err),
                }
            }
            () = tokio::time::sleep_until(idle_deadline) => {
                tracing::debug!(session_id = params.session_id, "live voice session idle timeout reached");
                break Ok(());
            }
        }
        if let Some(b) = billing.as_deref()
            && let Err(err) = b.check_daily_ceiling()
        {
            break Err(err);
        }
    };
    drop(reader_guard);
    drop(transport);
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

#[cfg(test)]
#[path = "live_voice_tests.rs"]
mod tests;
