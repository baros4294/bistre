//! Loopback WebSocket and mock-transport tests for unified Live Voice transport and RAII teardown.

use std::sync::{Arc, Mutex};
use std::time::Duration;

use base64::Engine as _;
use bistre_protocol::{EngineEvent, ProviderDialect, lock_or_recover};
use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{broadcast, mpsc, watch};
use tokio::task::{AbortHandle, JoinHandle};

use super::{
    LiveFrameTransport, LiveOutbound, LiveSessionParams, LiveVoiceManager, LiveVoiceSessionConfig,
    TransportFut, drive_live_protocol,
};
use crate::media::live_voice_ws::{WsReaderMsg, compute_ws_accept};
use crate::voice::LIVE_VOICE_CHANNEL_CAP;

type TestResult = Result<(), Box<dyn std::error::Error>>;

const TEST_TIMEOUT: Duration = Duration::from_secs(3);

fn loopback_session_cfg(port: u16) -> LiveVoiceSessionConfig {
    LiveVoiceSessionConfig {
        provider: crate::test_support::provider(
            ProviderDialect::OpenAi,
            &format!("http://127.0.0.1:{port}/v1"),
        ),
        keys: crate::test_support::keys(&["sk-test"]),
        model: "test-live-model".to_owned(),
        voice: "alloy".to_owned(),
        system_prompt: "Be concise.".to_owned(),
        auth_mode: crate::providers::AuthMode::Native,
        extra_headers: Vec::new(),
        allow_insecure_http: true,
        billing: None,
    }
}

async fn server_ws_handshake(stream: &mut TcpStream) -> Result<(), String> {
    let mut req = Vec::with_capacity(512);
    let mut byte = [0_u8; 1];
    while req.len() < 8_192 {
        let n = stream
            .read(&mut byte)
            .await
            .map_err(|e| format!("read req: {e}"))?;
        if n == 0 {
            return Err("eof before handshake".to_owned());
        }
        req.push(byte[0]);
        if req.ends_with(b"\r\n\r\n") {
            break;
        }
    }
    let text = String::from_utf8_lossy(&req);
    let ws_key = text
        .lines()
        .find_map(|line| {
            let (name, val) = line.split_once(':')?;
            name.trim()
                .eq_ignore_ascii_case("sec-websocket-key")
                .then(|| val.trim().to_owned())
        })
        .ok_or_else(|| "missing Sec-WebSocket-Key".to_owned())?;
    let accept = compute_ws_accept(&ws_key);
    let resp = format!(
        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {accept}\r\n\r\n"
    );
    stream
        .write_all(resp.as_bytes())
        .await
        .map_err(|e| format!("write resp: {e}"))?;
    stream.flush().await.map_err(|e| format!("flush resp: {e}"))
}

async fn read_client_frame(stream: &mut TcpStream) -> Result<Option<(u8, Vec<u8>)>, String> {
    let mut head = [0_u8; 2];
    match stream.read_exact(&mut head).await {
        Ok(_) => {}
        Err(e) if e.kind() == std::io::ErrorKind::UnexpectedEof => return Ok(None),
        Err(e) => return Err(format!("read hdr: {e}")),
    }
    let opcode = head[0] & 0x0F;
    let masked = (head[1] & 0x80) != 0;
    let len = match head[1] & 0x7F {
        126 => {
            let mut ext = [0_u8; 2];
            stream
                .read_exact(&mut ext)
                .await
                .map_err(|e| format!("read len16: {e}"))?;
            usize::from(u16::from_be_bytes(ext))
        }
        n => usize::from(n),
    };
    let mut mask = [0_u8; 4];
    if masked {
        stream
            .read_exact(&mut mask)
            .await
            .map_err(|e| format!("read mask: {e}"))?;
    }
    let mut payload = vec![0_u8; len];
    if len > 0 {
        stream
            .read_exact(&mut payload)
            .await
            .map_err(|e| format!("read body: {e}"))?;
    }
    if masked {
        for (b, m) in payload.iter_mut().zip(mask.iter().cycle()) {
            *b ^= m;
        }
    }
    Ok(Some((opcode, payload)))
}

async fn write_server_text_frame(stream: &mut TcpStream, text: &str) -> Result<(), String> {
    let payload = text.as_bytes();
    let mut frame = Vec::with_capacity(payload.len().saturating_add(4));
    frame.push(0x81);
    if payload.len() < 126 {
        frame.push(u8::try_from(payload.len()).map_err(|e| e.to_string())?);
    } else {
        frame.push(126);
        let len16 = u16::try_from(payload.len()).map_err(|e| e.to_string())?;
        frame.extend_from_slice(&len16.to_be_bytes());
    }
    frame.extend_from_slice(payload);
    stream
        .write_all(&frame)
        .await
        .map_err(|e| format!("write frame: {e}"))?;
    stream
        .flush()
        .await
        .map_err(|e| format!("flush frame: {e}"))
}

async fn wait_for_state(
    events_rx: &mut broadcast::Receiver<crate::BroadcastEvent>,
    expected: &str,
) -> Result<(), String> {
    tokio::time::timeout(TEST_TIMEOUT, async {
        loop {
            match events_rx.recv().await {
                Ok(ev)
                    if matches!(
                        ev.event(),
                        EngineEvent::LiveVoiceState { state, .. } if state == expected
                    ) =>
                {
                    return Ok(());
                }
                Ok(_) => {}
                Err(err) => return Err(format!("events_rx error waiting for {expected}: {err}")),
            }
        }
    })
    .await
    .map_err(|_| format!("timed out waiting for state {expected}"))?
}

#[derive(Default)]
struct MockTransportLog {
    sent_texts: Vec<String>,
    sent_pongs: Vec<Vec<u8>>,
    close_count: usize,
    reader_handle: Option<JoinHandle<()>>,
}

type InboundTxSlot = Arc<Mutex<Option<mpsc::Sender<WsReaderMsg>>>>;

struct MockFrameTransport {
    log: Arc<Mutex<MockTransportLog>>,
    inbound_tx_slot: InboundTxSlot,
}

impl MockFrameTransport {
    fn new() -> (Self, Arc<Mutex<MockTransportLog>>, InboundTxSlot) {
        let log = Arc::new(Mutex::new(MockTransportLog::default()));
        let inbound_tx_slot = Arc::new(Mutex::new(None));
        let transport = Self {
            log: Arc::clone(&log),
            inbound_tx_slot: Arc::clone(&inbound_tx_slot),
        };
        (transport, log, inbound_tx_slot)
    }
}

impl LiveFrameTransport for MockFrameTransport {
    fn spawn_reader(&mut self, tx: mpsc::Sender<WsReaderMsg>) -> Option<AbortHandle> {
        *lock_or_recover(&self.inbound_tx_slot, "mock_inbound_tx") = Some(tx);
        let handle = crate::task_spawn::spawn_erased(std::future::pending::<()>());
        let abort = handle.abort_handle();
        lock_or_recover(&self.log, "mock_log").reader_handle = Some(handle);
        Some(abort)
    }

    fn send_text(&mut self, text: String) -> TransportFut<'_> {
        lock_or_recover(&self.log, "mock_log").sent_texts.push(text);
        Box::pin(std::future::ready(Ok(())))
    }

    fn send_pong(&mut self, payload: Vec<u8>) -> TransportFut<'_> {
        lock_or_recover(&self.log, "mock_log")
            .sent_pongs
            .push(payload);
        Box::pin(std::future::ready(Ok(())))
    }

    fn send_close(&mut self) -> TransportFut<'_> {
        lock_or_recover(&self.log, "mock_log").close_count += 1;
        Box::pin(std::future::ready(Ok(())))
    }
}

async fn assert_reader_cancelled(log: &Arc<Mutex<MockTransportLog>>) -> TestResult {
    let handle = lock_or_recover(log, "mock_log")
        .reader_handle
        .take()
        .ok_or("expected spawned reader handle")?;
    let join_res = tokio::time::timeout(TEST_TIMEOUT, handle).await?;
    let err = join_res
        .err()
        .ok_or("reader task must be aborted via RAII guard")?;
    assert!(err.is_cancelled());
    Ok(())
}

/// Stopping a session with a full mic PCM queue delivers RFC 6455 Close (`0x8`), closes the TCP
/// socket immediately (peer observes EOF), aborts the reader, and emits `"closed"`.
#[tokio::test]
async fn stop_session_sends_close_frame_closes_socket_and_emits_closed_with_full_queue()
-> TestResult {
    let listener = TcpListener::bind("127.0.0.1:0").await?;
    let port = listener.local_addr()?.port();
    let server = crate::task_spawn::spawn_erased_value(async move {
        let (mut stream, _) = listener.accept().await.map_err(|e| e.to_string())?;
        server_ws_handshake(&mut stream).await?;
        let setup = read_client_frame(&mut stream)
            .await?
            .ok_or_else(|| "missing setup frame".to_owned())?;
        if setup.0 != 0x1 {
            return Err(format!("expected text setup frame, got {}", setup.0));
        }
        let mut saw_close = false;
        while let Some((opcode, _)) =
            tokio::time::timeout(TEST_TIMEOUT, read_client_frame(&mut stream))
                .await
                .map_err(|_| "timed out waiting for close/eof".to_owned())??
        {
            if opcode == 0x8 {
                saw_close = true;
            }
        }
        Ok::<bool, String>(saw_close)
    });

    let mgr = Arc::new(LiveVoiceManager::new());
    let (events_tx, mut events_rx) = broadcast::channel(64);
    let sid = mgr.start_session(loopback_session_cfg(port), events_tx)?;
    wait_for_state(&mut events_rx, "listening").await?;

    let b64 = base64::engine::general_purpose::STANDARD.encode([0_u8; 32]);
    for _ in 0..LIVE_VOICE_CHANNEL_CAP.saturating_add(4) {
        mgr.send_pcm_chunk(&sid, b64.clone())?;
    }
    mgr.stop_session(&sid);

    wait_for_state(&mut events_rx, "closed").await?;
    let saw_close = server.await??;
    assert!(
        saw_close,
        "loopback server must receive RFC 6455 Close frame before EOF"
    );
    Ok(())
}

/// Loopback `OpenAI` Realtime barge-in (`input_audio_buffer.speech_started`) transmits
/// `{"type":"response.cancel"}` and `stop_all` delivers Close + EOF + `"closed"`.
#[tokio::test]
async fn loopback_openai_barge_in_sends_response_cancel_and_stop_all_closes_cleanly() -> TestResult
{
    let listener = TcpListener::bind("127.0.0.1:0").await?;
    let port = listener.local_addr()?.port();
    let server = crate::task_spawn::spawn_erased_value(async move {
        let (mut stream, _) = listener.accept().await.map_err(|e| e.to_string())?;
        server_ws_handshake(&mut stream).await?;
        let _setup = read_client_frame(&mut stream).await?;
        let pcm_b64 = base64::engine::general_purpose::STANDARD.encode([1_u8; 320]);
        let audio_msg = format!(r#"{{"type":"response.output_audio.delta","delta":"{pcm_b64}"}}"#);
        write_server_text_frame(&mut stream, &audio_msg).await?;
        write_server_text_frame(
            &mut stream,
            r#"{"type":"input_audio_buffer.speech_started"}"#,
        )
        .await?;
        let (op, body) = tokio::time::timeout(TEST_TIMEOUT, read_client_frame(&mut stream))
            .await
            .map_err(|_| "timed out waiting for response.cancel".to_owned())??
            .ok_or_else(|| "unexpected eof before response.cancel".to_owned())?;
        let cancel_text = String::from_utf8(body).map_err(|e| e.to_string())?;
        let close_frame = tokio::time::timeout(TEST_TIMEOUT, read_client_frame(&mut stream))
            .await
            .map_err(|_| "timed out waiting for close frame".to_owned())??;
        let eof = tokio::time::timeout(TEST_TIMEOUT, read_client_frame(&mut stream))
            .await
            .map_err(|_| "timed out waiting for immediate socket EOF".to_owned())??;
        Ok::<(u8, String, Option<u8>, bool), String>((
            op,
            cancel_text,
            close_frame.map(|(c, _)| c),
            eof.is_none(),
        ))
    });

    let mgr = Arc::new(LiveVoiceManager::new());
    let (events_tx, mut events_rx) = broadcast::channel(64);
    let _sid = mgr.start_session(loopback_session_cfg(port), events_tx)?;
    wait_for_state(&mut events_rx, "interrupted").await?;
    mgr.stop_all();
    wait_for_state(&mut events_rx, "closed").await?;

    let (op, cancel_text, close_op, saw_eof) = server.await??;
    assert_eq!(op, 0x1);
    assert_eq!(cancel_text, r#"{"type":"response.cancel"}"#);
    assert_eq!(close_op, Some(0x8));
    assert!(saw_eof, "server must observe immediate TCP EOF after Close");
    Ok(())
}

/// Unified `drive_live_protocol` dispatches `response.cancel`, Pong, and graceful Close through
/// `LiveFrameTransport` (exercising the same path used by Windows `WinHttpWsSession`).
#[tokio::test]
async fn unified_driver_dispatches_barge_in_cancel_pong_and_close_on_mock_transport() -> TestResult
{
    let (transport, log, inbound_slot) = MockFrameTransport::new();
    let (tx, mut rx) = mpsc::channel(LIVE_VOICE_CHANNEL_CAP);
    let (close_tx, mut close_rx) = watch::channel(false);
    let (events_tx, mut events_rx) = broadcast::channel(32);

    let driver = crate::task_spawn::spawn_erased_value(async move {
        let params = LiveSessionParams {
            session_id: "mock-1",
            dialect: ProviderDialect::OpenAi,
            model: "test-live-model",
            voice: "alloy",
            system_prompt: "Be brief.",
        };
        drive_live_protocol(
            Box::new(transport),
            &params,
            &mut rx,
            &mut close_rx,
            &events_tx,
            None,
        )
        .await
    });

    wait_for_state(&mut events_rx, "listening").await?;
    let inbound_tx = lock_or_recover(&inbound_slot, "mock_inbound_tx")
        .clone()
        .ok_or("missing mock inbound sender")?;
    let pcm_b64 = base64::engine::general_purpose::STANDARD.encode([2_u8; 320]);
    let delta = format!(r#"{{"type":"response.output_audio.delta","delta":"{pcm_b64}"}}"#);
    inbound_tx.send(Ok(Some((0x1, delta.into_bytes())))).await?;
    inbound_tx
        .send(Ok(Some((
            0x1,
            br#"{"type":"input_audio_buffer.speech_started"}"#.to_vec(),
        ))))
        .await?;
    inbound_tx.send(Ok(Some((0x9, b"ping!".to_vec())))).await?;
    wait_for_state(&mut events_rx, "interrupted").await?;

    let valid_b64 = base64::engine::general_purpose::STANDARD.encode([0_u8; 16]);
    while tx
        .try_send(LiveOutbound::PcmChunk(valid_b64.clone()))
        .is_ok()
    {}
    close_tx.send(true)?;
    driver.await??;

    assert_reader_cancelled(&log).await?;
    let guard = lock_or_recover(&log, "mock_log");
    assert!(
        guard
            .sent_texts
            .iter()
            .any(|t| t == r#"{"type":"response.cancel"}"#),
        "unified driver must transmit response.cancel through LiveFrameTransport::send_text"
    );
    assert_eq!(guard.sent_pongs, vec![b"ping!".to_vec()]);
    assert_eq!(guard.close_count, 1);
    Ok(())
}

/// Invalid base64 PCM input returns `live_pcm_b64` and aborts the reader task via `AbortOnDrop`.
#[tokio::test]
async fn invalid_base64_pcm_aborts_reader_via_raii_guard() -> TestResult {
    let (transport, log, _inbound_slot) = MockFrameTransport::new();
    let (tx, mut rx) = mpsc::channel(4);
    let (_close_tx, mut close_rx) = watch::channel(false);
    let (events_tx, mut events_rx) = broadcast::channel(16);

    let driver = crate::task_spawn::spawn_erased_value(async move {
        let params = LiveSessionParams {
            session_id: "mock-b64",
            dialect: ProviderDialect::OpenAi,
            model: "test-live-model",
            voice: "alloy",
            system_prompt: "",
        };
        drive_live_protocol(
            Box::new(transport),
            &params,
            &mut rx,
            &mut close_rx,
            &events_tx,
            None,
        )
        .await
    });

    wait_for_state(&mut events_rx, "listening").await?;
    tx.send(LiveOutbound::PcmChunk("!!!not-valid-base64!!!".to_owned()))
        .await?;
    let err = driver
        .await?
        .err()
        .ok_or("invalid base64 PCM must return an error")?;
    assert_eq!(err.detail_code.as_deref(), Some("live_pcm_b64"));
    assert_reader_cancelled(&log).await?;
    Ok(())
}

/// Forced outer task cancellation aborts the spawned reader task via `AbortOnDrop`.
#[tokio::test]
async fn forced_driver_abort_aborts_reader_via_raii_guard() -> TestResult {
    let (transport, log, _inbound_slot) = MockFrameTransport::new();
    let (_tx, mut rx) = mpsc::channel(4);
    let (_close_tx, mut close_rx) = watch::channel(false);
    let (events_tx, mut events_rx) = broadcast::channel(16);

    let driver = crate::task_spawn::spawn_erased_value(async move {
        let params = LiveSessionParams {
            session_id: "mock-abort",
            dialect: ProviderDialect::OpenAi,
            model: "test-live-model",
            voice: "alloy",
            system_prompt: "",
        };
        drive_live_protocol(
            Box::new(transport),
            &params,
            &mut rx,
            &mut close_rx,
            &events_tx,
            None,
        )
        .await
    });

    wait_for_state(&mut events_rx, "listening").await?;
    driver.abort();
    let join_err = driver
        .await
        .err()
        .ok_or("aborted driver task must return JoinError")?;
    assert!(join_err.is_cancelled());
    assert_reader_cancelled(&log).await?;
    Ok(())
}

/// Loopback TCP server sends an abnormal Close frame (1008 Policy Violation); the manager must
/// propagate a structured `<Failure>: <Cause>. <Fix>` error detail instead of reporting `closed`.
#[tokio::test]
async fn loopback_abnormal_close_frame_emits_structured_error_state() -> TestResult {
    let listener = TcpListener::bind("127.0.0.1:0").await?;
    let port = listener.local_addr()?.port();
    let server_task = crate::task_spawn::spawn_erased_value(async move {
        let (mut socket, _) = listener.accept().await.map_err(|e| e.to_string())?;
        server_ws_handshake(&mut socket).await?;
        let _setup = read_client_frame(&mut socket).await?;
        let mut close_payload = 1008_u16.to_be_bytes().to_vec();
        close_payload.extend_from_slice(b"quota_exceeded");
        let mut frame = vec![0x88, u8::try_from(close_payload.len()).unwrap_or(0)];
        frame.extend_from_slice(&close_payload);
        socket
            .write_all(&frame)
            .await
            .map_err(|e| format!("write close: {e}"))?;
        socket.flush().await.map_err(|e| format!("flush: {e}"))
    });

    let mgr = Arc::new(LiveVoiceManager::new());
    let (events_tx, mut events_rx) = broadcast::channel(32);
    let _sid = mgr.start_session(loopback_session_cfg(port), events_tx)?;
    wait_for_state(&mut events_rx, "listening").await?;

    let err_detail = tokio::time::timeout(TEST_TIMEOUT, async {
        loop {
            if let Ok(ev) = events_rx.recv().await
                && let EngineEvent::LiveVoiceState { state, detail, .. } = ev.into_event()
                && state == "error"
            {
                return detail;
            }
        }
    })
    .await?
    .ok_or("expected structured error detail")?;
    assert!(err_detail.contains("Live voice disconnected:"));
    assert!(err_detail.contains("1008"));
    assert!(err_detail.contains("quota_exceeded"));
    assert!(err_detail.contains('.'));
    server_task.await??;
    Ok(())
}

/// Loopback TCP server sends an RFC 6455 violating frame (non-zero RSV1 bit); the decoder must
/// fail closed and surface a structured `<Failure>: <Cause>. <Fix>` error.
#[tokio::test]
async fn loopback_malformed_rsv_frame_fails_closed_with_structured_error() -> TestResult {
    let listener = TcpListener::bind("127.0.0.1:0").await?;
    let port = listener.local_addr()?.port();
    let server_task = crate::task_spawn::spawn_erased_value(async move {
        let (mut socket, _) = listener.accept().await.map_err(|e| e.to_string())?;
        server_ws_handshake(&mut socket).await?;
        let _setup = read_client_frame(&mut socket).await?;
        // FIN=1, RSV1=1 (0x40), opcode=text (0x1), len=2 ("{}")
        socket
            .write_all(&[0xC1, 0x02, b'{', b'}'])
            .await
            .map_err(|e| format!("write bad rsv: {e}"))?;
        socket.flush().await.map_err(|e| format!("flush: {e}"))
    });

    let mgr = Arc::new(LiveVoiceManager::new());
    let (events_tx, mut events_rx) = broadcast::channel(32);
    let _sid = mgr.start_session(loopback_session_cfg(port), events_tx)?;
    wait_for_state(&mut events_rx, "listening").await?;

    let err_detail = tokio::time::timeout(TEST_TIMEOUT, async {
        loop {
            if let Ok(ev) = events_rx.recv().await
                && let EngineEvent::LiveVoiceState { state, detail, .. } = ev.into_event()
                && state == "error"
            {
                return detail;
            }
        }
    })
    .await?
    .ok_or("expected structured error detail")?;
    assert!(err_detail.contains("Live voice stream interrupted:"));
    assert!(err_detail.contains("ws_reserved_bits"));
    server_task.await??;
    Ok(())
}

/// Mid-utterance `stop_session` while model audio is streaming emits `interrupted` + `closed`
/// and sends a valid RFC 6455 normal Close frame (`1000`).
#[tokio::test]
async fn loopback_mid_utterance_cancel_sends_normal_close_1000() -> TestResult {
    let listener = TcpListener::bind("127.0.0.1:0").await?;
    let port = listener.local_addr()?.port();
    let server_task = crate::task_spawn::spawn_erased_value(async move {
        let (mut socket, _) = listener.accept().await.map_err(|e| e.to_string())?;
        server_ws_handshake(&mut socket).await?;
        let _setup = read_client_frame(&mut socket).await?;
        let pcm = vec![0x22_u8; super::STREAM_CHUNK_PCM_BYTES];
        let b64 = base64::engine::general_purpose::STANDARD.encode(&pcm);
        let delta = format!(r#"{{"type":"response.output_audio.delta","delta":"{b64}"}}"#);
        write_server_text_frame(&mut socket, &delta).await?;
        let close = tokio::time::timeout(TEST_TIMEOUT, read_client_frame(&mut socket))
            .await
            .map_err(|_| "timed out waiting for close frame".to_owned())??;
        Ok::<Option<(u8, Vec<u8>)>, String>(close)
    });

    let mgr = Arc::new(LiveVoiceManager::new());
    let (events_tx, mut events_rx) = broadcast::channel(32);
    let sid = mgr.start_session(loopback_session_cfg(port), events_tx)?;
    wait_for_state(&mut events_rx, "speaking").await?;
    mgr.stop_session(&sid);
    wait_for_state(&mut events_rx, "interrupted").await?;
    wait_for_state(&mut events_rx, "closed").await?;

    let close = server_task.await??;
    assert_eq!(close, Some((0x8, 1000_u16.to_be_bytes().to_vec())));
    Ok(())
}

struct HangingCloseTransport {
    log: Arc<Mutex<MockTransportLog>>,
}

impl LiveFrameTransport for HangingCloseTransport {
    fn spawn_reader(&mut self, _tx: mpsc::Sender<WsReaderMsg>) -> Option<AbortHandle> {
        let handle = crate::task_spawn::spawn_erased(std::future::pending::<()>());
        let abort = handle.abort_handle();
        lock_or_recover(&self.log, "mock_log").reader_handle = Some(handle);
        Some(abort)
    }

    fn send_text(&mut self, text: String) -> TransportFut<'_> {
        lock_or_recover(&self.log, "mock_log").sent_texts.push(text);
        Box::pin(std::future::ready(Ok(())))
    }

    fn send_pong(&mut self, _payload: Vec<u8>) -> TransportFut<'_> {
        Box::pin(std::future::ready(Ok(())))
    }

    fn send_close(&mut self) -> TransportFut<'_> {
        lock_or_recover(&self.log, "mock_log").close_count += 1;
        Box::pin(std::future::pending())
    }
}

/// A stalled `send_close` on local close must time out within `LIVE_CLOSE_FRAME_TIMEOUT` so
/// `drive_live_protocol` returns cleanly and aborts the reader via RAII.
#[tokio::test]
async fn drive_live_protocol_bounds_stalled_close_frame_and_aborts_reader() -> TestResult {
    let log = Arc::new(Mutex::new(MockTransportLog::default()));
    let transport = HangingCloseTransport {
        log: Arc::clone(&log),
    };
    let params = LiveSessionParams {
        session_id: "live-stalled-close",
        dialect: ProviderDialect::OpenAi,
        model: "test-live-model",
        voice: "alloy",
        system_prompt: "",
    };
    let (_tx, mut rx) = mpsc::channel(LIVE_VOICE_CHANNEL_CAP);
    let (close_tx, mut close_rx) = watch::channel(false);
    let (events_tx, _events_rx) = broadcast::channel(16);

    close_tx.send(true)?;
    let res = tokio::time::timeout(
        Duration::from_secs(3),
        drive_live_protocol(
            Box::new(transport),
            &params,
            &mut rx,
            &mut close_rx,
            &events_tx,
            None,
        ),
    )
    .await?;
    assert!(res.is_ok());
    assert_eq!(lock_or_recover(&log, "mock_log").close_count, 1);
    assert_reader_cancelled(&log).await?;
    Ok(())
}
