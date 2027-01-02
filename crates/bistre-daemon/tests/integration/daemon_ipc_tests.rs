//! The daemon connection end to end: the RPC table, `LocalIpcEngine` over a real pipe or
//! socket, the event stream with replay after a reconnect, and the single writer.

use std::path::Path;
use std::sync::Arc;
use std::time::Duration;

use bistre_protocol::{DiagnosticKey, EngineEvent, ThreadMode};

use super::launch_support::{DesktopEngine, open_in_process};
use bistre_core::daemon_rpc::{
    ENGINE_RPC_CLASSIFICATIONS, ENGINE_RPC_METHODS, binary_rpc_handler_names, dispatch_engine_rpc,
    json_rpc_handler_names, try_dispatch_binary_body_rpc, try_dispatch_binary_rpc,
};
use bistre_core::{EngineClient, EngineEventReceiver, InProcessEngine, LocalIpcEngine, VaultKey};
use bistre_daemon::daemon_serve::{AttachedApps, serve_ipc_connection};
use bistre_ipc_client::SUBSCRIBE_EVENTS;

pub(crate) type TestResult = Result<(), Box<dyn std::error::Error>>;

fn test_engine(dir: &Path) -> Result<Arc<InProcessEngine>, Box<dyn std::error::Error>> {
    Ok(InProcessEngine::open(dir, None)?)
}

#[cfg(windows)]
fn test_endpoint(_dir: &Path) -> String {
    format!(r"\\.\pipe\bistre-test-{}", uuid::Uuid::now_v7().simple())
}

#[cfg(unix)]
fn test_endpoint(dir: &Path) -> String {
    dir.join("d.sock").to_string_lossy().into_owned()
}

#[cfg(windows)]
type TestStream = tokio::net::windows::named_pipe::NamedPipeServer;
#[cfg(unix)]
type TestStream = tokio::net::UnixStream;

fn spawn_test_listener<F, Fut>(
    endpoint: &str,
    handler: F,
) -> std::io::Result<bistre_runtime::task_spawn::ErasedJoinHandle<std::io::Result<()>>>
where
    F: Fn(TestStream) -> Fut + Send + Sync + 'static,
    Fut: Future<Output = ()> + Send + 'static,
{
    #[cfg(windows)]
    let mut server = tokio::net::windows::named_pipe::ServerOptions::new().create(endpoint)?;
    #[cfg(windows)]
    let endpoint = endpoint.to_owned();
    #[cfg(unix)]
    let listener = {
        bistre_ipc_client::client::prepare_unix_socket_dir(endpoint)
            .map_err(|err| std::io::Error::other(err.to_string()))?;
        tokio::net::UnixListener::bind(endpoint)?
    };
    let handler = Arc::new(handler);
    Ok(bistre_runtime::task_spawn::spawn_erased_value(async move {
        let mut conns = bistre_runtime::task_spawn::ErasedJoinSet::new();
        loop {
            #[cfg(windows)]
            let stream = {
                server.connect().await?;
                let next =
                    tokio::net::windows::named_pipe::ServerOptions::new().create(&endpoint)?;
                std::mem::replace(&mut server, next)
            };
            #[cfg(unix)]
            let (stream, _) = listener.accept().await?;
            conns.spawn(handler(stream));
        }
    }))
}

/// Serves `engine` at `endpoint` the way the daemon does. Listening starts before this
/// returns, so a client may connect at once; aborting the task closes every connection it
/// accepted.
fn serve(
    engine: Arc<InProcessEngine>,
    endpoint: &str,
    apps: Arc<AttachedApps>,
) -> std::io::Result<bistre_runtime::task_spawn::ErasedJoinHandle<std::io::Result<()>>> {
    spawn_test_listener(endpoint, move |stream| {
        let (engine, apps) = (Arc::clone(&engine), Arc::clone(&apps));
        async move {
            serve_ipc_connection(engine.as_ref(), stream, &apps).await;
        }
    })
}

/// Waits up to 10 s for `check` to hold.
async fn eventually(mut check: impl FnMut() -> bool) -> bool {
    for _ in 0..200 {
        if check() {
            return true;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    check()
}

/// Waits up to 10 s for a diagnostic event with `detail`.
async fn receive_detail(rx: &mut EngineEventReceiver, detail: &str) -> bool {
    let wait = async {
        loop {
            match rx.recv().await {
                Ok(EngineEvent::DiagnosticRaised { detail_code, .. })
                    if detail_code.as_deref() == Some(detail) =>
                {
                    return true;
                }
                Ok(_) | Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => {}
                Err(tokio::sync::broadcast::error::RecvError::Closed) => return false,
            }
        }
    };
    tokio::time::timeout(Duration::from_secs(10), wait)
        .await
        .is_ok_and(|received| received)
}

fn log_diagnostic(engine: &InProcessEngine, detail: &str) {
    engine.emit_logged_for_test(
        None,
        EngineEvent::DiagnosticRaised {
            key: DiagnosticKey::ProviderStreamInterrupted,
            detail_code: Some(detail.to_owned()),
        },
    );
}

/// Every method in the table is answered: a call with arguments that do not fit is refused
/// as bad arguments, never as an unknown method. Names are unique and the stream is not one.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn every_engine_method_has_a_daemon_route() -> TestResult {
    let dir = tempfile::tempdir()?;
    let engine = test_engine(dir.path())?;
    let unique: std::collections::HashSet<_> = ENGINE_RPC_METHODS.iter().collect();
    assert_eq!(unique.len(), ENGINE_RPC_METHODS.len());
    assert!(!ENGINE_RPC_METHODS.contains(&SUBSCRIBE_EVENTS));
    for &(method, want_wait, want_mut) in ENGINE_RPC_CLASSIFICATIONS {
        assert_eq!(
            bistre_protocol::classify_rpc_method(method),
            (want_wait, want_mut),
            "bistre_protocol::classify_rpc_method drifted for {method}"
        );
    }
    let bad_params = serde_json::value::to_raw_value("not arguments")?;
    for method in ENGINE_RPC_METHODS {
        let mut missing_body = None;
        let err = match dispatch_engine_rpc(engine.as_ref(), method, &bad_params)
            .await
            .err()
        {
            Some(e) if e.detail_code.as_deref() == Some("unknown_rpc_method") => {
                if let Some(res) =
                    try_dispatch_binary_rpc(engine.as_ref(), method, bad_params.get()).await
                {
                    res.err()
                } else if let Some(res) = try_dispatch_binary_body_rpc(
                    engine.as_ref(),
                    method,
                    &bad_params,
                    &mut missing_body,
                )
                .await
                {
                    res.err()
                } else {
                    Some(e)
                }
            }
            other => other,
        };
        assert_eq!(
            err.and_then(|e| e.detail_code).as_deref(),
            Some("rpc_params"),
            "{method}"
        );
    }
    let null_params = Box::<serde_json::value::RawValue>::default();
    let unknown = dispatch_engine_rpc(engine.as_ref(), "no_such_method", &null_params)
        .await
        .err();
    assert_eq!(
        unknown.and_then(|e| e.detail_code).as_deref(),
        Some("unknown_rpc_method")
    );
    Ok(())
}

/// Binary-backed RPCs must never be registered in the JSON dispatch table so unused
/// `RpcJsonFuture` / `to_payload` wrappers are never monomorphized for them.
#[test]
fn binary_json_rpc_dispatch_tables_are_strictly_disjoint() {
    let bin_names = binary_rpc_handler_names();
    let json_names = json_rpc_handler_names();

    let bin_set: std::collections::HashSet<&str> = bin_names.iter().copied().collect();
    assert_eq!(
        bin_set.len(),
        bin_names.len(),
        "duplicate entry in BINARY_RPC_HANDLERS"
    );
    assert_eq!(bin_set.len(), 52, "expected 52 binary-backed RPCs");

    let overlap: Vec<&str> = json_names
        .iter()
        .copied()
        .filter(|name| bin_set.contains(name))
        .collect();
    assert!(
        overlap.is_empty(),
        "binary-backed methods must not appear in JSON dispatch table: {overlap:?}"
    );
}

/// Every `EngineClient` RPC must either be called from `apps/bistre_app/lib/bridge/`
/// (by RPC method name or `bistre_<method>` C-ABI symbol) or be listed in this
/// explicit daemon-only allowlist.
#[test]
fn engine_rpcs_match_flutter_bridge_callers_or_daemon_allowlist() -> TestResult {
    const DAEMON_ONLY_RPCS: &[&str] = &[
        "get_checkpoint_blob",
        "latest_event_cursor",
        "replay_events_after",
    ];
    let bridge_dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../apps/bistre_app/lib/bridge");
    let mut bridge_tokens = std::collections::HashSet::<String>::new();
    for entry in std::fs::read_dir(&bridge_dir)? {
        let path = entry?.path();
        if path.extension().and_then(|ext| ext.to_str()) != Some("dart") {
            continue;
        }
        let text = bistre_protocol::read_bounded_to_string(&path, 4 * 1024 * 1024)?;
        for quote in ['\'', '"'] {
            for token in text.split(quote).skip(1).step_by(2) {
                if !token.is_empty()
                    && token
                        .bytes()
                        .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_')
                {
                    bridge_tokens.insert(token.to_owned());
                    if let Some(stripped) = token.strip_prefix("bistre_") {
                        bridge_tokens.insert(stripped.to_owned());
                    }
                }
            }
        }
    }

    let allowlist: std::collections::HashSet<&str> = DAEMON_ONLY_RPCS.iter().copied().collect();
    let rpc_set: std::collections::HashSet<&str> = ENGINE_RPC_METHODS.iter().copied().collect();

    let orphaned: Vec<&str> = ENGINE_RPC_METHODS
        .iter()
        .copied()
        .filter(|name| !bridge_tokens.contains(*name) && !allowlist.contains(*name))
        .collect();
    assert!(
        orphaned.is_empty(),
        "EngineClient RPCs not called from Flutter bridge and not in DAEMON_ONLY_RPCS: {orphaned:?}"
    );

    let stale_allowlist: Vec<&str> = DAEMON_ONLY_RPCS
        .iter()
        .copied()
        .filter(|name| !rpc_set.contains(*name) || bridge_tokens.contains(*name))
        .collect();
    assert!(
        stale_allowlist.is_empty(),
        "DAEMON_ONLY_RPCS contains unknown or Flutter-called RPCs: {stale_allowlist:?}"
    );
    Ok(())
}

/// Calls through the pipe return the engine's values and its exact errors, and payloads
/// larger than the old 8 MiB frame cross both ways.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn calls_cross_the_connection_with_their_values_errors() -> TestResult {
    let dir = tempfile::tempdir()?;
    let engine = test_engine(dir.path())?;
    let endpoint = test_endpoint(dir.path());
    let server = serve(
        Arc::clone(&engine),
        &endpoint,
        Arc::new(AttachedApps::default()),
    )?;
    let ipc = LocalIpcEngine::connect(endpoint, None).await?;

    let thread = ipc
        .create_thread(
            None,
            "Over the pipe".to_owned(),
            ThreadMode::Act,
            None,
            None,
        )
        .await?;
    let node = ipc
        .append_node(
            thread.id.clone(),
            None,
            bistre_protocol::NodeRole::User,
            "hello".to_owned(),
            Some(r#"{"model_id":"test-chat-model","interrupted":false}"#.to_owned()),
        )
        .await?;
    let window = ipc.list_nodes_window(thread.id.clone(), None, 10).await?;
    assert_eq!(window, engine.list_nodes(thread.id.clone()).await?);
    assert_eq!(window.first().map(|n| n.id.clone()), Some(node.id));
    assert_eq!(
        ipc.list_threads(None).await?,
        engine.list_threads(None).await?
    );
    assert_eq!(
        ipc.list_tree_outline(thread.id.clone()).await?,
        engine.list_tree_outline(thread.id.clone()).await?
    );

    // Errors keep their key and detail.
    let via_pipe = ipc
        .list_nodes_window(thread.id.clone(), Some("not-a-node".to_owned()), 10)
        .await
        .err();
    let direct = engine
        .list_nodes_window(thread.id, Some("not-a-node".to_owned()), 10)
        .await
        .err();
    assert!(via_pipe.is_some());
    assert_eq!(via_pipe, direct);

    let big = "x".repeat(9 * 1024 * 1024);
    ipc.set_kv_meta("big".to_owned(), big.clone()).await?;
    assert_eq!(ipc.get_kv_meta("big".to_owned()).await?, Some(big));

    ipc.shutdown().await?;
    server.abort();
    Ok(())
}

/// The app is attached exactly while its event stream is open.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn an_app_is_attached_while_its_stream_is_open() -> TestResult {
    let dir = tempfile::tempdir()?;
    let engine = test_engine(dir.path())?;
    let endpoint = test_endpoint(dir.path());
    let apps = Arc::new(AttachedApps::default());
    let server = serve(engine, &endpoint, Arc::clone(&apps))?;
    let ipc = LocalIpcEngine::connect(endpoint, None).await?;
    assert!(eventually(|| apps.any()).await);
    ipc.shutdown().await?;
    assert!(eventually(|| !apps.any()).await);
    server.abort();
    Ok(())
}

/// Live events arrive, and an event logged while the connection was down is replayed when
/// the app reconnects.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn events_arrive_live_replay_after_a_reconnect() -> TestResult {
    let dir = tempfile::tempdir()?;
    let engine = test_engine(dir.path())?;
    let endpoint = test_endpoint(dir.path());
    let apps = Arc::new(AttachedApps::default());
    let server = serve(Arc::clone(&engine), &endpoint, Arc::clone(&apps))?;
    let ipc = LocalIpcEngine::connect(endpoint.clone(), None).await?;
    let mut rx = ipc.subscribe_events();
    assert!(eventually(|| apps.any()).await);

    log_diagnostic(&engine, "live");
    assert!(receive_detail(&mut rx, "live").await);

    // The daemon goes away; something is logged while no app is attached.
    server.abort();
    assert!(eventually(|| !apps.any()).await);
    log_diagnostic(&engine, "while_away");
    #[cfg(unix)]
    std::fs::remove_file(&endpoint)?;
    let server = serve(Arc::clone(&engine), &endpoint, Arc::clone(&apps))?;
    assert!(receive_detail(&mut rx, "while_away").await);

    ipc.shutdown().await?;
    server.abort();
    Ok(())
}

/// A backlog past the replay cap skips its oldest events: the newest one logged while the
/// app was away still arrives.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_replay_past_the_cap_keeps_the_newest_events() -> TestResult {
    let dir = tempfile::tempdir()?;
    let engine = test_engine(dir.path())?;
    let endpoint = test_endpoint(dir.path());
    let apps = Arc::new(AttachedApps::default());
    let server = serve(Arc::clone(&engine), &endpoint, Arc::clone(&apps))?;
    let ipc = LocalIpcEngine::connect(endpoint.clone(), None).await?;
    let mut rx = ipc.subscribe_events();
    assert!(eventually(|| apps.any()).await);
    // Record cursor = 1 on the client before seeding the backlog so reconnect replays after it.
    log_diagnostic(&engine, "before_gap");
    assert!(receive_detail(&mut rx, "before_gap").await);

    // Seed the backlog directly in SQLite (no live broadcast) before stopping the server so the
    // reconnect loop's backoff budget is never spent waiting on 2k individual NTFS commits.
    let event = |detail: &str| EngineEvent::DiagnosticRaised {
        key: DiagnosticKey::ProviderStreamInterrupted,
        detail_code: Some(detail.to_owned()),
    };
    for _ in 0..bistre_daemon::daemon_serve::MAX_REPLAY_EVENTS + 10 {
        engine
            .storage()
            .append_engine_event_log(None, &event("backlog"))?;
    }
    engine
        .storage()
        .append_engine_event_log(None, &event("newest"))?;

    server.abort();
    assert!(eventually(|| !apps.any()).await);
    #[cfg(unix)]
    std::fs::remove_file(&endpoint)?;
    let server = serve(Arc::clone(&engine), &endpoint, Arc::clone(&apps))?;
    assert!(receive_detail(&mut rx, "newest").await);

    ipc.shutdown().await?;
    server.abort();
    Ok(())
}

/// Only one process writes a data folder: a second in-process open is refused while the
/// first holds the folder, and allowed once it is gone.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_second_writer_is_refused() -> TestResult {
    let dir = tempfile::tempdir()?;
    let first = open_in_process(dir.path(), Some(VaultKey::generate()?))?;
    assert!(matches!(first, DesktopEngine::InProcess(..)));
    let second = open_in_process(dir.path(), Some(VaultKey::generate()?)).err();
    assert_eq!(
        second.and_then(|e| e.detail_code).as_deref(),
        Some("data_folder_busy")
    );
    let (engine, lock) = first.into_parts();
    engine.shutdown().await?;
    drop((engine, lock));
    let third = open_in_process(dir.path(), Some(VaultKey::generate()?))?;
    let (engine, _lock) = third.into_parts();
    engine.shutdown().await?;
    Ok(())
}

/// A daemon already answering for the folder is used; the app never opens the database.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_running_daemon_is_used_instead_of_the_database() -> TestResult {
    let dir = tempfile::tempdir()?;
    let engine = test_engine(dir.path())?;
    let endpoint = bistre_ipc_client::client::daemon_ipc_endpoint(dir.path());
    let server = serve(
        Arc::clone(&engine),
        &endpoint,
        Arc::new(AttachedApps::default()),
    )?;
    let desktop = super::launch_support::open_desktop_engine(dir.path(), None).await?;
    assert!(matches!(desktop, DesktopEngine::Daemon(_)));
    let (app, lock) = desktop.into_parts();
    assert!(lock.is_none());
    assert_eq!(app.health().await?.core_version, bistre_core::CORE_VERSION);
    app.shutdown().await?;
    server.abort();
    #[cfg(unix)]
    super::ipc_hardening_tests::cleanup_unix_test_socket(&endpoint);
    Ok(())
}

/// `transcribe_dictation_audio` reads raw WAV bytes from `DaemonRpcRequest::binary_body`,
/// rejects missing binary bodies with `rpc_params`, and rejects empty clips with `dictation_empty`.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn transcribe_dictation_audio_reads_binary_body_rejects_missing() -> TestResult {
    let dir = tempfile::tempdir()?;
    let engine = test_engine(dir.path())?;

    let null_params = serde_json::value::RawValue::from_string("null".to_owned())?;
    for (mut body, expected_detail) in [(None, "rpc_params"), (Some(Vec::new()), "dictation_empty")]
    {
        let err = try_dispatch_binary_body_rpc(
            engine.as_ref(),
            "transcribe_dictation_audio",
            &null_params,
            &mut body,
        )
        .await
        .ok_or("expected transcribe_dictation_audio handler")?
        .err();
        assert_eq!(
            err.as_ref().map(|e| e.key),
            Some(DiagnosticKey::InvalidInput)
        );
        assert_eq!(
            err.and_then(|e| e.detail_code).as_deref(),
            Some(expected_detail)
        );
    }

    let sample_wav = b"RIFFtest-wav-payload".to_vec();
    let mut wav_body = Some(sample_wav.clone());
    let via_rpc = try_dispatch_binary_body_rpc(
        engine.as_ref(),
        "transcribe_dictation_audio",
        &null_params,
        &mut wav_body,
    )
    .await
    .ok_or("expected transcribe_dictation_audio handler")?
    .err();
    let direct = engine.transcribe_dictation_audio(sample_wav).await.err();
    assert!(via_rpc.is_some());
    assert_eq!(via_rpc, direct);

    let live_params = serde_json::value::RawValue::from_string(r#"["missing-live"]"#.to_owned())?;
    let mut missing_pcm = None;
    let missing_err = try_dispatch_binary_body_rpc(
        engine.as_ref(),
        "send_live_voice_pcm_chunk",
        &live_params,
        &mut missing_pcm,
    )
    .await
    .ok_or("expected send_live_voice_pcm_chunk handler")?
    .err();
    assert_eq!(
        missing_err.and_then(|e| e.detail_code).as_deref(),
        Some("rpc_params")
    );

    let mut odd_pcm = Some(vec![0xAA]);
    let odd_err = try_dispatch_binary_body_rpc(
        engine.as_ref(),
        "send_live_voice_pcm_chunk",
        &live_params,
        &mut odd_pcm,
    )
    .await
    .ok_or("expected send_live_voice_pcm_chunk handler")?
    .err();
    assert_eq!(
        odd_err.and_then(|e| e.detail_code).as_deref(),
        Some("live_pcm_invalid")
    );
    Ok(())
}

type CapturedRpc = (usize, bistre_protocol::DaemonRpcRequest);
type CaptureServer = (
    bistre_runtime::task_spawn::ErasedJoinHandle<std::io::Result<()>>,
    tokio::sync::oneshot::Receiver<CapturedRpc>,
);

/// Serves one `SUBSCRIBE_EVENTS` stream and captures the first multiplexed RPC request along with
/// its binary wire byte length, replying with `reply_payload`.
fn serve_capture_one_rpc(
    endpoint: &str,
    reply_payload: serde_json::Value,
) -> std::io::Result<CaptureServer> {
    use bistre_ipc_client::framing::{read_ipc_frame, write_ipc_frame};
    use bistre_protocol::{BinaryIpcFrame as _, DaemonRpcRequest, DaemonRpcResponse};

    let (req_tx, req_rx) = tokio::sync::oneshot::channel();
    let req_tx = Arc::new(tokio::sync::Mutex::new(Some(req_tx)));
    let handle = spawn_test_listener(endpoint, move |mut stream| {
        let (req_tx, reply_payload) = (Arc::clone(&req_tx), reply_payload.clone());
        async move {
            let Ok(first) = read_ipc_frame::<_, DaemonRpcRequest>(&mut stream).await else {
                return;
            };
            let Ok(ack_payload) = serde_json::value::to_raw_value(&true) else {
                return;
            };
            let ack = DaemonRpcResponse::ok_json(first.request_id, ack_payload);
            if write_ipc_frame(&mut stream, &ack).await.is_err() {
                return;
            }
            if first.method == SUBSCRIBE_EVENTS {
                std::future::pending::<()>().await;
            }
            if first.method != bistre_ipc_client::client::IPC_MUX_OPEN {
                return;
            }
            let Ok(req) = read_ipc_frame::<_, DaemonRpcRequest>(&mut stream).await else {
                return;
            };
            let mut wire = Vec::new();
            if req.encode_binary(&mut wire).is_err() {
                return;
            }
            let Ok(reply_raw) = serde_json::value::to_raw_value(&reply_payload) else {
                return;
            };
            let resp = DaemonRpcResponse::ok_json(req.request_id, reply_raw);
            if let Some(tx) = req_tx.lock().await.take()
                && tx.send((wire.len(), req)).is_err()
            {
                return;
            }
            if write_ipc_frame(&mut stream, &resp).await.is_err() {
                tracing::debug!("capture mock response write failed");
            }
        }
    })?;
    Ok((handle, req_rx))
}

/// Captures the wire `DaemonRpcRequest` sent by `LocalIpcEngine::transcribe_dictation_audio` for a
/// 30-second 16 kHz mono WAV clip (960,044 bytes) and verifies the binary wire frame carries raw
/// bytes directly with zero base64 inflation.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn transcribe_dictation_audio_ipc_uses_raw_binary_wire_payload() -> TestResult {
    const MAX_DESKTOP_WAV_BYTES: usize = 960_000 + 44;
    const MAX_BINARY_WIRE_BYTES: usize = MAX_DESKTOP_WAV_BYTES + 256;

    let dir = tempfile::tempdir()?;
    let endpoint = test_endpoint(dir.path());
    let (mock_server, req_rx) = serve_capture_one_rpc(
        &endpoint,
        serde_json::Value::String("transcribed ok".to_owned()),
    )?;

    let wav: Vec<u8> = (0..MAX_DESKTOP_WAV_BYTES)
        .map(|i| u8::try_from(i % 251))
        .collect::<Result<Vec<u8>, _>>()?;
    let ipc = LocalIpcEngine::connect(endpoint, None).await?;
    let transcript = ipc.transcribe_dictation_audio(wav.clone()).await?;
    assert_eq!(transcript, "transcribed ok");

    let (wire_len, captured) = req_rx.await?;
    assert_eq!(captured.method, "transcribe_dictation_audio");
    assert!(
        wire_len < MAX_BINARY_WIRE_BYTES,
        "expected binary IPC frame < {MAX_BINARY_WIRE_BYTES} bytes, got {wire_len}"
    );
    assert_eq!(captured.binary_body.as_deref(), Some(wav.as_slice()));

    ipc.shutdown().await?;
    mock_server.abort();
    Ok(())
}

/// Captures the wire `DaemonRpcRequest` sent by `LocalIpcEngine::send_live_voice_pcm_chunk`
/// and verifies raw PCM16 bytes travel over `FrameKind::RpcRequestBin` without base64 inflation.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn send_live_voice_pcm_chunk_ipc_uses_raw_binary_wire_payload() -> TestResult {
    let dir = tempfile::tempdir()?;
    let endpoint = test_endpoint(dir.path());
    let (mock_server, req_rx) = serve_capture_one_rpc(&endpoint, serde_json::Value::Null)?;

    let pcm = vec![0x5A_u8; 3_200];
    let ipc = LocalIpcEngine::connect(endpoint, None).await?;
    ipc.send_live_voice_pcm_chunk("live-sid-1".to_owned(), pcm.clone())
        .await?;

    let (wire_len, captured) = req_rx.await?;
    assert_eq!(captured.method, "send_live_voice_pcm_chunk");
    assert_eq!(captured.params.get(), r#"["live-sid-1"]"#);
    assert!(
        wire_len < pcm.len() + 128,
        "expected raw binary PCM frame without base64 inflation, got {wire_len} bytes"
    );
    assert_eq!(captured.binary_body.as_deref(), Some(pcm.as_slice()));

    ipc.shutdown().await?;
    mock_server.abort();
    Ok(())
}

async fn open_raw_event_stream(
    engine: Arc<InProcessEngine>,
) -> Result<
    (
        tokio::task::JoinHandle<()>,
        tokio::io::DuplexStream,
        bistre_protocol::DaemonEventFrame,
    ),
    Box<dyn std::error::Error>,
> {
    use bistre_ipc_client::framing::{read_ipc_frame, write_ipc_frame};
    use bistre_protocol::{DaemonEventFrame, DaemonRpcRequest, IPC_PROTOCOL_VERSION};

    let (mut client, server) = tokio::io::duplex(256 * 1024);
    let apps = Arc::new(AttachedApps::default());
    let server_task = bistre_runtime::task_spawn::spawn_erased(async move {
        serve_ipc_connection(engine.as_ref(), server, &apps).await;
    });
    let req = DaemonRpcRequest {
        protocol_version: IPC_PROTOCOL_VERSION,
        request_id: 1,
        method: SUBSCRIBE_EVENTS.to_owned(),
        params: serde_json::value::to_raw_value(&serde_json::json!([null]))?,
        binary_body: None,
    };
    write_ipc_frame(&mut client, &req).await?;
    let initial: DaemonEventFrame = read_ipc_frame(&mut client).await?;
    assert!(initial.event.is_none());
    Ok((server_task, client, initial))
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn stream_events_skips_unlogged_replay_deduplicates_persisted() -> TestResult {
    use bistre_ipc_client::framing::read_ipc_frame;
    use bistre_protocol::{DaemonEventFrame, NodeRole, PowerGuardStatus};

    let dir = tempfile::tempdir()?;
    let engine = test_engine(dir.path())?;
    let thread = engine
        .create_thread(None, "StreamTest".to_owned(), ThreadMode::Act, None, None)
        .await?;
    let (server_task, mut client, initial) = open_raw_event_stream(Arc::clone(&engine)).await?;
    let base_cursor = initial.cursor;

    // 1. Unlogged events arrive with an unchanged cursor.
    let draft_ev = EngineEvent::DraftSaved {
        thread_id: thread.id.clone(),
        updated_at_ms: 42,
    };
    let power_ev = EngineEvent::PowerStatusChanged {
        status: PowerGuardStatus::default(),
    };
    let voice_ev = EngineEvent::LiveVoiceState {
        session_id: "sess-1".to_owned(),
        state: "connected".to_owned(),
        detail: None,
    };
    for ev in [draft_ev.clone(), power_ev.clone(), voice_ev.clone()] {
        engine.emit_event_for_test(ev.clone());
        let frame: DaemonEventFrame = read_ipc_frame(&mut client).await?;
        assert_eq!(frame.cursor, base_cursor);
        assert_eq!(frame.event, Some(ev));
    }

    // 2. Mixed-mode NodeCommitted: unlogged append_node keeps cursor unchanged.
    let unlogged_node = engine
        .append_node(
            thread.id.clone(),
            None,
            NodeRole::User,
            "unlogged".to_owned(),
            None,
        )
        .await?;
    let frame: DaemonEventFrame = read_ipc_frame(&mut client).await?;
    assert_eq!(frame.cursor, base_cursor);
    assert_eq!(
        frame.event,
        Some(EngineEvent::NodeCommitted {
            node: unlogged_node.clone(),
        })
    );

    // 3. Mixed-mode NodeCommitted: logged emission advances cursor and delivers once.
    let logged_node_ev = EngineEvent::NodeCommitted {
        node: unlogged_node,
    };
    engine.emit_logged_for_test(Some(thread.id.clone()), logged_node_ev.clone());
    let logged_frame: DaemonEventFrame = read_ipc_frame(&mut client).await?;
    assert!(logged_frame.cursor > base_cursor);
    assert_eq!(logged_frame.event, Some(logged_node_ev));

    // 4. Persisted DiagnosticRaised advances cursor and is deduplicated (followed directly by sentinel).
    log_diagnostic(&engine, "dedup_check");
    engine.emit_event_for_test(draft_ev.clone());
    let diag_frame: DaemonEventFrame = read_ipc_frame(&mut client).await?;
    assert!(diag_frame.cursor > logged_frame.cursor);
    assert_eq!(
        diag_frame.event,
        Some(EngineEvent::DiagnosticRaised {
            key: DiagnosticKey::ProviderStreamInterrupted,
            detail_code: Some("dedup_check".to_owned()),
        })
    );
    let sentinel_frame: DaemonEventFrame = read_ipc_frame(&mut client).await?;
    assert_eq!(sentinel_frame.cursor, diag_frame.cursor);
    assert_eq!(sentinel_frame.event, Some(draft_ev));

    drop(client);
    server_task.await?;
    Ok(())
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn stream_events_live_throughput_probe() -> TestResult {
    use bistre_ipc_client::framing::read_ipc_frame;
    use bistre_protocol::DaemonEventFrame;
    use std::io::Write as _;

    let dir = tempfile::tempdir()?;
    {
        let seed_engine = test_engine(dir.path())?;
        for i in 0..400_u32 {
            seed_engine.storage().append_engine_event_log(
                None,
                &EngineEvent::DiagnosticRaised {
                    key: DiagnosticKey::ProviderStreamInterrupted,
                    detail_code: Some(format!("seed_{i}")),
                },
            )?;
        }
    }
    // Reopen so the in-memory replay ring is empty while SQLite has persisted rows.
    let engine = test_engine(dir.path())?;
    let (server_task, mut client, initial) = open_raw_event_stream(Arc::clone(&engine)).await?;

    let unlogged_count: usize = 200;
    let t0 = std::time::Instant::now();
    for i in 0..unlogged_count {
        let ev = EngineEvent::DraftSaved {
            thread_id: "t-bench".to_owned(),
            updated_at_ms: i64::try_from(i)?,
        };
        engine.emit_event_for_test(ev);
        let frame: DaemonEventFrame = read_ipc_frame(&mut client).await?;
        assert_eq!(frame.cursor, initial.cursor);
    }
    let unlogged_elapsed = t0.elapsed();

    let logged_count: usize = 50;
    let t1 = std::time::Instant::now();
    for i in 0..logged_count {
        log_diagnostic(&engine, &format!("live_{i}"));
        let frame: DaemonEventFrame = read_ipc_frame(&mut client).await?;
        assert!(frame.cursor > initial.cursor);
    }
    let logged_elapsed = t1.elapsed();

    let mut out = std::io::stdout().lock();
    if writeln!(
        out,
        "[STREAM_EVENTS_BENCH] unlogged={unlogged_count} in {:.2}ms ({:.0} ev/s) | logged={logged_count} in {:.2}ms ({:.0} ev/s)",
        unlogged_elapsed.as_secs_f64() * 1000.0,
        f64::from(u32::try_from(unlogged_count)?) / unlogged_elapsed.as_secs_f64().max(1e-6),
        logged_elapsed.as_secs_f64() * 1000.0,
        f64::from(u32::try_from(logged_count)?) / logged_elapsed.as_secs_f64().max(1e-6),
    )
    .is_err()
    {
        tracing::debug!("bench stdout closed");
    }

    drop(client);
    server_task.await?;
    Ok(())
}

/// Content-bearing events logged via `without_content()` must be deduplicated against the live
/// broadcast event so subscribers receive exactly ONE frame with intact content and never a
/// blank-content replay copy preceding it.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn live_event_dedupes_preserving_content() -> TestResult {
    let dir = tempfile::tempdir()?;
    let engine = test_engine(dir.path())?;
    let endpoint = test_endpoint(dir.path());
    let apps = Arc::new(AttachedApps::with_epoch(777));
    let server = serve(Arc::clone(&engine), &endpoint, Arc::clone(&apps))?;

    let mut sub = bistre_ipc_client::relaunch::subscribe_events(&endpoint, None).await?;
    let ready: bistre_protocol::DaemonEventFrame =
        bistre_ipc_client::client::read_ipc_frame(&mut sub).await?;
    assert_eq!(ready.daemon_epoch, 777);
    assert!(ready.event.is_none());

    let thread =
        engine
            .storage()
            .create_thread(None, "Dedupe test", ThreadMode::Act, None, None)?;
    let node = engine.storage().append_node(
        thread.id.clone(),
        None,
        bistre_protocol::NodeRole::Assistant,
        "Intact live message content".to_owned(),
        None,
    )?;
    engine.emit_logged_for_test(
        Some(thread.id),
        EngineEvent::NodeCommitted { node: node.clone() },
    );

    let first: bistre_protocol::DaemonEventFrame =
        bistre_ipc_client::client::read_ipc_frame(&mut sub).await?;
    assert_eq!(first.daemon_epoch, 777);
    assert!(first.cursor > ready.cursor);
    match first.event {
        Some(EngineEvent::NodeCommitted { node: delivered }) => {
            assert_eq!(delivered.id, node.id);
            assert_eq!(delivered.content, "Intact live message content");
        }
        other => return Err(format!("expected intact NodeCommitted, got {other:?}").into()),
    }

    // No duplicate frame should follow.
    let second = tokio::time::timeout(
        Duration::from_millis(150),
        bistre_ipc_client::client::read_ipc_frame::<_, bistre_protocol::DaemonEventFrame>(&mut sub),
    )
    .await;
    assert!(
        second.is_err(),
        "unexpected duplicate event frame delivered: {second:?}"
    );

    drop(sub);
    server.abort();
    Ok(())
}

async fn call_raw_daemon_rpc(
    engine: Arc<InProcessEngine>,
    apps: Arc<AttachedApps>,
    id: u64,
    method: &str,
    params: serde_json::Value,
) -> Result<bistre_protocol::DaemonRpcResponse, Box<dyn std::error::Error>> {
    use bistre_ipc_client::framing::{read_ipc_frame, write_ipc_frame};
    use bistre_protocol::{DaemonRpcRequest, DaemonRpcResponse, IPC_PROTOCOL_VERSION};

    let (mut client, server_side) = tokio::io::duplex(256 * 1024);
    let task = bistre_runtime::task_spawn::spawn_erased(async move {
        serve_ipc_connection(engine.as_ref(), server_side, &apps).await;
    });
    let req = DaemonRpcRequest {
        protocol_version: IPC_PROTOCOL_VERSION,
        request_id: id,
        method: method.to_owned(),
        params: serde_json::value::to_raw_value(&params)?,
        binary_body: None,
    };
    write_ipc_frame(&mut client, &req).await?;
    let resp: DaemonRpcResponse = read_ipc_frame(&mut client).await?;
    task.await?;
    Ok(resp)
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn daemon_ipc_dispatches_binary_projection_rpcs_without_json() -> TestResult {
    use std::collections::BTreeMap;

    use bistre_protocol::{
        BinaryRpcPayload, NodeRole, RenderProjectionRequest, SettingId, SettingMutation,
        SettingValue, decode_render_projection, decode_setting_mutation_result,
        decode_settings_projection,
    };

    use bistre_core::daemon_rpc::EngineRenderClient as _;
    use bistre_core::daemon_rpc::EngineSettingsClient as _;

    let dir = tempfile::tempdir()?;
    let engine = test_engine(dir.path())?;
    let thread = engine
        .create_thread(
            None,
            "ProjectionIPC".to_owned(),
            ThreadMode::Act,
            None,
            None,
        )
        .await?;
    engine
        .append_node(
            thread.id.clone(),
            None,
            NodeRole::User,
            "Hello projection wire".to_owned(),
            None,
        )
        .await?;

    let apps = Arc::new(AttachedApps::default());
    let endpoint = test_endpoint(dir.path());
    let server = serve(Arc::clone(&engine), &endpoint, Arc::clone(&apps))?;

    let render_req = RenderProjectionRequest {
        thread_id: thread.id.clone(),
        selected_children: BTreeMap::new(),
        show_thinking_cards: true,
        show_tool_cards: true,
        is_streaming: false,
        streaming_text: None,
        streaming_thinking: None,
        before_node_id: None,
        from_node_id: None,
        limit: None,
    };

    let render_resp = call_raw_daemon_rpc(
        Arc::clone(&engine),
        Arc::clone(&apps),
        1,
        "get_thread_render_projection",
        serde_json::json!([render_req]),
    )
    .await?;
    let Some(BinaryRpcPayload::RenderProjectionBytes(render_bytes)) = render_resp.binary_payload
    else {
        return Err("expected RenderProjectionBytes on wire".into());
    };
    let expected_render = engine
        .get_thread_render_projection(render_req.clone())
        .await?;
    assert_eq!(decode_render_projection(&render_bytes)?, expected_render);

    let settings_resp = call_raw_daemon_rpc(
        Arc::clone(&engine),
        Arc::clone(&apps),
        2,
        "get_settings_projection",
        serde_json::json!([]),
    )
    .await?;
    let Some(BinaryRpcPayload::SettingsProjectionBytes(settings_bytes)) =
        settings_resp.binary_payload
    else {
        return Err("expected SettingsProjectionBytes on wire".into());
    };
    assert_eq!(
        decode_settings_projection(&settings_bytes)?,
        engine.get_settings_projection().await?
    );

    let mutation = SettingMutation {
        id: SettingId::ShowUserAvatar,
        value: SettingValue::Bool(false),
    };
    let mutation_resp = call_raw_daemon_rpc(
        Arc::clone(&engine),
        Arc::clone(&apps),
        3,
        "apply_setting_mutation",
        serde_json::json!([mutation]),
    )
    .await?;
    let Some(BinaryRpcPayload::SettingMutationResultBytes(mutation_bytes)) =
        mutation_resp.binary_payload
    else {
        return Err("expected SettingMutationResultBytes on wire".into());
    };
    assert_eq!(
        decode_setting_mutation_result(&mutation_bytes)?.projection,
        engine.get_settings_projection().await?
    );

    let ipc = LocalIpcEngine::connect(endpoint, None).await?;
    assert_eq!(
        ipc.get_thread_render_projection(render_req).await?,
        expected_render
    );
    assert_eq!(
        ipc.get_settings_projection().await?,
        engine.get_settings_projection().await?
    );
    let ipc_mut = ipc
        .apply_setting_mutation(SettingMutation {
            id: SettingId::ShowUserAvatar,
            value: SettingValue::Bool(true),
        })
        .await?;
    assert_eq!(ipc_mut.projection, engine.get_settings_projection().await?);

    ipc.shutdown().await?;
    server.abort();
    Ok(())
}

/// Fused `ipc_mux_boot` delivers `BootSnapshotBytes` and promotes the same connection to the
/// persistent mux loop while `subscribe_events` attaches asynchronously from `snap.event_cursor`.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn ipc_mux_boot_uses_single_mux_connection_resumes_events() -> TestResult {
    use std::sync::atomic::{AtomicUsize, Ordering};

    let dir = tempfile::tempdir()?;
    let engine = test_engine(dir.path())?;
    let canon = bistre_ipc_client::client::canonical_data_dir(dir.path());
    let endpoint = bistre_ipc_client::client::daemon_ipc_endpoint(&canon);
    let apps = Arc::new(AttachedApps::default());
    let accepted = Arc::new(AtomicUsize::new(0));
    let server = {
        let (engine, apps, accepted) = (
            Arc::clone(&engine),
            Arc::clone(&apps),
            Arc::clone(&accepted),
        );
        spawn_test_listener(&endpoint, move |stream| {
            let (engine, apps, accepted) = (
                Arc::clone(&engine),
                Arc::clone(&apps),
                Arc::clone(&accepted),
            );
            async move {
                accepted.fetch_add(1, Ordering::SeqCst);
                serve_ipc_connection(engine.as_ref(), stream, &apps).await;
            }
        })?
    };

    let (client, boot_bytes) =
        bistre_ipc_client::raw_client::IpcRawClient::open_desktop_with_boot_snapshot(
            dir.path(),
            None,
            80,
        )
        .await?;
    let decoded = bistre_protocol::decode_boot_snapshot_ui(&boot_bytes)?;
    let expected = engine.boot_snapshot(80).await?;
    assert_eq!(decoded.event_cursor, expected.event_cursor);
    assert_eq!(decoded.health.thread_count, expected.health.thread_count);
    assert_eq!(
        bistre_protocol::boot_snapshot_event_cursor(&boot_bytes),
        Some(u64::try_from(expected.event_cursor)?)
    );

    let mut rx = EngineEventReceiver::from_plain(client.subscribe_events());
    log_diagnostic(&engine, "after-mux-boot");
    assert!(
        receive_detail(&mut rx, "after-mux-boot").await,
        "deferred event follower must resume from boot snapshot cursor without dropping events"
    );
    assert!(
        eventually(|| apps.any()).await,
        "deferred subscribe_events must attach app"
    );

    let threads_resp = client.call_raw_response("list_threads", "[null]").await?;
    let threads_bytes = match threads_resp.binary_payload {
        Some(bistre_protocol::BinaryRpcPayload::ThreadsBytes(bytes)) => bytes,
        other => return Err(format!("expected ThreadsBytes, got {other:?}").into()),
    };
    assert_eq!(
        bistre_protocol::decode_thread_summaries(&threads_bytes)?,
        Vec::new()
    );
    assert_eq!(
        accepted.load(Ordering::SeqCst),
        2,
        "desktop boot must use exactly 1 promoted ipc_mux_boot stream + 1 async subscribe_events stream"
    );

    client.shutdown().await;
    server.abort();
    Ok(())
}

/// `ipc_mux_boot` fails closed on protocol or core semver mismatch without entering the mux loop.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn ipc_mux_boot_fails_closed_on_protocol_or_core_version_mismatch() -> TestResult {
    use bistre_protocol::{DaemonRpcRequest, DaemonRpcResponse, IPC_PROTOCOL_VERSION};

    let dir = tempfile::tempdir()?;
    let engine = test_engine(dir.path())?;
    let apps = Arc::new(AttachedApps::default());

    let (mut client_proto, server_proto) = tokio::io::duplex(64 * 1024);
    let srv_proto = bistre_runtime::task_spawn::spawn_erased({
        let (engine, apps) = (Arc::clone(&engine), Arc::clone(&apps));
        async move { serve_ipc_connection(engine.as_ref(), server_proto, &apps).await }
    });
    let bad_proto_req = DaemonRpcRequest {
        protocol_version: IPC_PROTOCOL_VERSION.saturating_sub(1),
        request_id: 1,
        method: bistre_ipc_client::client::IPC_MUX_BOOT.to_owned(),
        params: serde_json::value::to_raw_value(&(bistre_ipc_client::CORE_VERSION, 80usize))?,
        binary_body: None,
    };
    bistre_ipc_client::client::write_ipc_frame(&mut client_proto, &bad_proto_req).await?;
    let proto_resp: DaemonRpcResponse =
        bistre_ipc_client::client::read_ipc_frame(&mut client_proto).await?;
    let proto_err = proto_resp
        .error
        .ok_or("protocol mismatch must fail closed")?;
    assert_eq!(proto_err.key, DiagnosticKey::DaemonUnavailable);
    assert!(
        proto_err
            .detail_code
            .as_deref()
            .is_some_and(|code| code.starts_with("ipc_protocol_mismatch:"))
    );
    srv_proto.await?;

    let (mut client_ver, server_ver) = tokio::io::duplex(64 * 1024);
    let srv_ver = bistre_runtime::task_spawn::spawn_erased({
        let (engine, apps) = (Arc::clone(&engine), Arc::clone(&apps));
        async move { serve_ipc_connection(engine.as_ref(), server_ver, &apps).await }
    });
    let bad_ver_req = DaemonRpcRequest {
        protocol_version: IPC_PROTOCOL_VERSION,
        request_id: 2,
        method: bistre_ipc_client::client::IPC_MUX_BOOT.to_owned(),
        params: serde_json::value::to_raw_value(&("0.0.1", 80usize))?,
        binary_body: None,
    };
    bistre_ipc_client::client::write_ipc_frame(&mut client_ver, &bad_ver_req).await?;
    let ver_resp: DaemonRpcResponse =
        bistre_ipc_client::client::read_ipc_frame(&mut client_ver).await?;
    let ver_err = ver_resp
        .error
        .ok_or("core semver mismatch must fail closed")?;
    assert_eq!(ver_err.key, DiagnosticKey::DaemonUnavailable);
    assert!(
        ver_err
            .detail_code
            .as_deref()
            .is_some_and(|code| code.starts_with("daemon_core_version_mismatch:"))
    );
    srv_ver.await?;
    Ok(())
}

/// Verifies `get_checkpoint_blob` (`Some` and `None`) and `_host_linux_clipboard`
/// `LinuxClipboardBytes` wire dispatch over daemon IPC.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn binary_blob_host_rpcs_roundtrip_over_daemon_ipc() -> TestResult {
    use bistre_protocol::{BinaryRpcPayload, decode_linux_clipboard, decode_opt_raw_bytes};

    let dir = tempfile::tempdir()?;
    let engine = test_engine(dir.path())?;
    let thread = engine
        .create_thread(None, "BinBlob".to_owned(), ThreadMode::Act, None, None)
        .await?;
    let cp = engine.storage().save_workspace_checkpoint(
        thread.id.clone(),
        None,
        None,
        "/tmp/example.bin".to_owned(),
        "before-hash".to_owned(),
        "after-hash".to_owned(),
        b"raw\x00\xFFcheckpoint".to_vec(),
    )?;
    let apps = Arc::new(AttachedApps::default());

    let some_resp = call_raw_daemon_rpc(
        Arc::clone(&engine),
        Arc::clone(&apps),
        1,
        "get_checkpoint_blob",
        serde_json::json!([cp.id]),
    )
    .await?;
    let Some(BinaryRpcPayload::OptRawBytes(some_wire)) = some_resp.binary_payload else {
        return Err("expected OptRawBytes for existing checkpoint".into());
    };
    assert_eq!(
        decode_opt_raw_bytes(&some_wire)?,
        Some(b"raw\x00\xFFcheckpoint".to_vec())
    );

    let none_resp = call_raw_daemon_rpc(
        Arc::clone(&engine),
        Arc::clone(&apps),
        2,
        "get_checkpoint_blob",
        serde_json::json!(["missing-checkpoint-id"]),
    )
    .await?;
    let Some(BinaryRpcPayload::OptRawBytes(none_wire)) = none_resp.binary_payload else {
        return Err("expected OptRawBytes for missing checkpoint".into());
    };
    assert_eq!(decode_opt_raw_bytes(&none_wire)?, None);

    let clip_resp = call_raw_daemon_rpc(
        Arc::clone(&engine),
        Arc::clone(&apps),
        5,
        "_host_linux_clipboard",
        serde_json::Value::Null,
    )
    .await?;
    if let Some(BinaryRpcPayload::LinuxClipboardBytes(wire)) = clip_resp.binary_payload {
        let (_files, _png) = decode_linux_clipboard(&wire)?;
    } else {
        assert!(clip_resp.error.is_some());
    }
    Ok(())
}

/// `reclaim_idle_memory` reaches the daemon over IPC, evicts the SQLite writer thread back to
/// `Pending { conn_open: false }`, keeps `AttachedApps::last_activity_ms` untouched, and lets the
/// next write respawn the writer transparently.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn reclaim_idle_memory_evicts_daemon_writer_without_bumping() -> TestResult {
    let dir = tempfile::tempdir()?;
    let engine = test_engine(dir.path())?;
    let endpoint = test_endpoint(dir.path());
    let apps = Arc::new(AttachedApps::default());
    let server = serve(Arc::clone(&engine), &endpoint, Arc::clone(&apps))?;
    let ipc = LocalIpcEngine::connect(endpoint, None).await?;

    ipc.set_kv_meta("reclaim-probe".to_owned(), "before".to_owned())
        .await?;
    assert!(matches!(
        engine.storage().writer_lifecycle_state(),
        bistre_storage::WriterLifecycleState::Running { .. }
    ));

    let activity_before = apps.last_activity_ms();
    tokio::time::sleep(Duration::from_millis(15)).await;
    ipc.reclaim_idle_memory().await?;

    assert_eq!(
        engine.storage().writer_lifecycle_state(),
        bistre_storage::WriterLifecycleState::Pending { conn_open: false }
    );
    assert_eq!(apps.last_activity_ms(), activity_before);

    ipc.set_kv_meta("reclaim-probe".to_owned(), "after".to_owned())
        .await?;
    assert_eq!(
        ipc.get_kv_meta("reclaim-probe".to_owned()).await?,
        Some("after".to_owned())
    );
    assert!(matches!(
        engine.storage().writer_lifecycle_state(),
        bistre_storage::WriterLifecycleState::Running { .. }
    ));

    server.abort();
    Ok(())
}
