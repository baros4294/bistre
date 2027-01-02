//! Unit tests for [`IpcMuxPool`].

use super::*;
use crate::client::MAX_IPC_FRAME_BYTES;

#[tokio::test]
async fn oversized_frame_fails_locally_without_dialing() {
    let pool = IpcMuxPool::new("tcp://127.0.0.1:1".to_owned());
    let coordinator = RelaunchCoordinator::default();
    let req = DaemonRpcRequest {
        protocol_version: IPC_PROTOCOL_VERSION,
        request_id: 1,
        method: "get_kv_meta".to_owned(),
        params: Box::default(),
        binary_body: Some(vec![b'x'; MAX_IPC_FRAME_BYTES + 128]),
    };
    let res = pool
        .call(req, Duration::from_secs(1), &coordinator, None, None)
        .await;
    assert!(
        matches!(
            res,
            Err(MuxCallError::NotSent(ref e))
                if e.detail_code.as_deref() == Some("ipc_frame_too_large")
        ),
        "oversized payload must fail locally with NotSent(ipc_frame_too_large), got {res:?}"
    );
}

#[tokio::test]
async fn close_now_tears_down_held_conn() {
    let pool = IpcMuxPool::new("tcp://127.0.0.1:1".to_owned());
    let (tx, _rx) = tokio::sync::mpsc::channel(1);
    let alive = Arc::new(AtomicBool::new(true));
    let fake_conn = Arc::new(MuxConnection {
        outbound_tx: tx,
        pending: Arc::new(Mutex::new(std::collections::HashMap::new())),
        alive: Arc::clone(&alive),
        shutdown: Arc::new(tokio::sync::Notify::new()),
        reader_task: Mutex::new(Some(crate::task_spawn::spawn_erased(async {}))),
        writer_task: Mutex::new(Some(crate::task_spawn::spawn_erased(async {}))),
    });
    *pool.active_conn.lock() = Some(Arc::clone(&fake_conn));
    // Hold the async conn mutex to simulate an in-flight dial/connect.
    let _held = pool.conn.lock().await;
    pool.close_now();
    assert!(
        !alive.load(Ordering::Acquire),
        "close_now must close active_conn even under conn.try_lock() contention"
    );
}

#[cfg(unix)]
async fn serve_unknown_diag_then_ok(listener: tokio::net::UnixListener) {
    use crate::client::write_raw_ipc_frame;
    use crate::framing::read_ipc_frame;

    let Ok((mut stream, _)) = listener.accept().await else {
        return;
    };
    let Ok(open_req) = read_ipc_frame::<_, DaemonRpcRequest>(&mut stream).await else {
        return;
    };
    let ack = DaemonRpcResponse::ok_json(
        open_req.request_id,
        serde_json::value::to_raw_value(&true).unwrap_or_else(|_| Box::default()),
    );
    if write_ipc_frame(&mut stream, &ack).await.is_err() {
        return;
    }
    let Ok(req1) = read_ipc_frame::<_, DaemonRpcRequest>(&mut stream).await else {
        return;
    };
    // Craft a binary RpcResponse (0x02) error (status=1) frame carrying an unknown diagnostic key.
    let mut raw_unknown_resp = Vec::new();
    raw_unknown_resp.push(0x02);
    raw_unknown_resp.extend_from_slice(&IPC_PROTOCOL_VERSION.to_le_bytes());
    raw_unknown_resp.extend_from_slice(&req1.request_id.to_le_bytes());
    raw_unknown_resp.push(1);
    let key_bytes = b"diag.future.feature";
    raw_unknown_resp.extend_from_slice(&u32::try_from(key_bytes.len()).unwrap_or(0).to_le_bytes());
    raw_unknown_resp.extend_from_slice(key_bytes);
    raw_unknown_resp.push(1);
    let detail_bytes = b"future_code";
    raw_unknown_resp
        .extend_from_slice(&u32::try_from(detail_bytes.len()).unwrap_or(0).to_le_bytes());
    raw_unknown_resp.extend_from_slice(detail_bytes);
    if write_raw_ipc_frame(&mut stream, &raw_unknown_resp)
        .await
        .is_err()
    {
        return;
    }
    let Ok(req2) = read_ipc_frame::<_, DaemonRpcRequest>(&mut stream).await else {
        return;
    };
    let ok_resp = DaemonRpcResponse::ok_json(
        req2.request_id,
        serde_json::value::to_raw_value(&serde_json::json!({ "ok": true }))
            .unwrap_or_else(|_| Box::default()),
    );
    if write_ipc_frame(&mut stream, &ok_resp).await.is_err() {
        tracing::debug!("mock mux server write failed");
    }
}

#[cfg(unix)]
#[tokio::test]
async fn mux_conn_survives_unknown_diagnostic_key() -> Result<(), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let endpoint = format!("{}/mux-unknown-diag.sock", dir.path().display());
    let listener = tokio::net::UnixListener::bind(&endpoint)?;
    let server = crate::task_spawn::spawn_erased(serve_unknown_diag_then_ok(listener));

    let pool = IpcMuxPool::new(endpoint);
    let coordinator = RelaunchCoordinator::default();
    let make_req = |request_id| DaemonRpcRequest {
        protocol_version: IPC_PROTOCOL_VERSION,
        request_id,
        method: "health".to_owned(),
        params: Box::default(),
        binary_body: None,
    };
    let resp1 = pool
        .call(
            make_req(1),
            Duration::from_secs(2),
            &coordinator,
            None,
            None,
        )
        .await
        .map_err(|e| format!("first mux call failed: {e:?}"))?;
    assert_eq!(
        resp1.error.as_ref().map(|e| e.key),
        Some(DiagnosticKey::Unknown)
    );
    assert_eq!(
        resp1.error.as_ref().and_then(|e| e.detail_code.as_deref()),
        Some("future_code")
    );

    let resp2 = pool
        .call(
            make_req(2),
            Duration::from_secs(2),
            &coordinator,
            None,
            None,
        )
        .await
        .map_err(|e| format!("second mux call failed: {e:?}"))?;
    assert!(resp2.error.is_none());
    let resp2_val: serde_json::Value = serde_json::from_str(resp2.payload.get())?;
    assert_eq!(resp2_val, serde_json::json!({ "ok": true }));

    pool.close_now();
    server.abort();
    Ok(())
}

#[cfg(unix)]
mod unix_roundtrip_tests {
    use std::sync::atomic::AtomicUsize;

    use super::*;
    use crate::client::{MAX_INLINE_IPC_FRAME_BYTES, prepare_unix_socket_dir, read_ipc_frame};

    type TestResult = Result<(), Box<dyn std::error::Error>>;

    fn spawn_mux_echo_server(
        endpoint: &str,
        accept_count: Arc<AtomicUsize>,
    ) -> Result<tokio::task::JoinHandle<()>, Box<dyn std::error::Error>> {
        prepare_unix_socket_dir(endpoint)?;
        let listener = tokio::net::UnixListener::bind(endpoint)?;
        Ok(crate::task_spawn::spawn_erased(async move {
            while let Ok((mut stream, _)) = listener.accept().await {
                accept_count.fetch_add(1, Ordering::SeqCst);
                crate::task_spawn::spawn_erased(async move {
                    let Ok(open_req) = read_ipc_frame::<_, DaemonRpcRequest>(&mut stream).await
                    else {
                        return;
                    };
                    if open_req.method != IPC_MUX_OPEN {
                        return;
                    }
                    let ack = DaemonRpcResponse::ok_json(open_req.request_id, Box::default());
                    if write_ipc_frame(&mut stream, &ack).await.is_err() {
                        return;
                    }
                    while let Ok(req) = read_ipc_frame::<_, DaemonRpcRequest>(&mut stream).await {
                        let params_val =
                            serde_json::from_str::<serde_json::Value>(req.params.get())
                                .unwrap_or(serde_json::Value::Null);
                        let blob_len = params_val
                            .get("blob")
                            .and_then(serde_json::Value::as_str)
                            .map_or(0, str::len);
                        let resp = DaemonRpcResponse::ok_json(
                            req.request_id,
                            serde_json::value::to_raw_value(&serde_json::json!({
                                "method": req.method,
                                "blob_len": blob_len,
                            }))
                            .unwrap_or_else(|_| Box::default()),
                        );
                        if write_ipc_frame(&mut stream, &resp).await.is_err() {
                            break;
                        }
                    }
                });
            }
        }))
    }

    fn spawn_single_shot_server(
        endpoint: &str,
    ) -> Result<tokio::task::JoinHandle<()>, Box<dyn std::error::Error>> {
        prepare_unix_socket_dir(endpoint)?;
        let listener = tokio::net::UnixListener::bind(endpoint)?;
        Ok(crate::task_spawn::spawn_erased(async move {
            while let Ok((mut stream, _)) = listener.accept().await {
                crate::task_spawn::spawn_erased(async move {
                    let Ok(req) = read_ipc_frame::<_, DaemonRpcRequest>(&mut stream).await else {
                        return;
                    };
                    let resp = if req.method == IPC_MUX_OPEN {
                        DaemonRpcResponse::from_error(
                            req.request_id,
                            BistreError::with_detail(
                                DiagnosticKey::InvalidInput,
                                "unknown_rpc_method",
                            ),
                        )
                    } else {
                        DaemonRpcResponse::ok_json(
                            req.request_id,
                            serde_json::value::to_raw_value(&serde_json::json!({
                                "method": req.method,
                                "params": req.params,
                            }))
                            .unwrap_or_else(|_| Box::default()),
                        )
                    };
                    if let Err(err) = write_ipc_frame(&mut stream, &resp).await {
                        tracing::debug!(diagnostic = %err, "single-shot mock write failed");
                    }
                });
            }
        }))
    }

    fn rpc_req(request_id: u64, method: &str, params: &serde_json::Value) -> DaemonRpcRequest {
        DaemonRpcRequest {
            protocol_version: IPC_PROTOCOL_VERSION,
            request_id,
            method: method.to_owned(),
            params: serde_json::value::to_raw_value(params).unwrap_or_else(|_| Box::default()),
            binary_body: None,
        }
    }

    #[tokio::test]
    async fn mux_calls_roundtrip_pre_encoded_frames() -> TestResult {
        let dir = tempfile::tempdir()?;
        let endpoint = format!("{}/mux_rt.sock", dir.path().display());
        let accepts = Arc::new(AtomicUsize::new(0));
        let server = spawn_mux_echo_server(&endpoint, Arc::clone(&accepts))?;
        let pool = IpcMuxPool::new(endpoint);
        let coordinator = RelaunchCoordinator::default();
        let timeout = Duration::from_secs(10);

        let inline_resp = pool
            .call(
                rpc_req(10, "inline_ping", &serde_json::json!({ "blob": "hello" })),
                timeout,
                &coordinator,
                None,
                None,
            )
            .await
            .map_err(|e| format!("inline mux call failed: {e:?}"))?;
        assert_eq!(inline_resp.request_id, 10);
        let inline_payload: serde_json::Value = serde_json::from_str(inline_resp.payload.get())?;
        assert_eq!(
            inline_payload
                .get("method")
                .and_then(serde_json::Value::as_str),
            Some("inline_ping")
        );
        assert_eq!(
            inline_payload
                .get("blob_len")
                .and_then(serde_json::Value::as_u64),
            Some(5)
        );

        let chunked_len = MAX_INLINE_IPC_FRAME_BYTES + 64 * 1024;
        let chunked_req = rpc_req(
            11,
            "chunked_upload",
            &serde_json::json!({ "blob": "c".repeat(chunked_len) }),
        );
        let chunked_resp = pool
            .call(chunked_req, timeout, &coordinator, None, None)
            .await
            .map_err(|e| format!("chunked mux call failed: {e:?}"))?;
        assert_eq!(chunked_resp.request_id, 11);
        let chunked_payload: serde_json::Value = serde_json::from_str(chunked_resp.payload.get())?;
        assert_eq!(
            chunked_payload
                .get("blob_len")
                .and_then(serde_json::Value::as_u64),
            Some(u64::try_from(chunked_len)?)
        );
        assert_eq!(accepts.load(Ordering::SeqCst), 1);

        pool.close_now();
        server.abort();
        Ok(())
    }

    #[tokio::test]
    async fn oversized_call_preserves_healthy_mux_conn() -> TestResult {
        let dir = tempfile::tempdir()?;
        let endpoint = format!("{}/mux_oversized.sock", dir.path().display());
        let accepts = Arc::new(AtomicUsize::new(0));
        let server = spawn_mux_echo_server(&endpoint, Arc::clone(&accepts))?;
        let pool = IpcMuxPool::new(endpoint);
        let coordinator = RelaunchCoordinator::default();
        let timeout = Duration::from_secs(10);

        let first = pool
            .call(
                rpc_req(1, "warmup", &serde_json::json!({ "blob": "hi" })),
                timeout,
                &coordinator,
                None,
                None,
            )
            .await
            .map_err(|e| format!("warmup call failed: {e:?}"))?;
        assert_eq!(first.request_id, 1);

        let oversized_req = rpc_req(
            2,
            "too_big",
            &serde_json::json!({ "blob": "x".repeat(MAX_IPC_FRAME_BYTES + 64) }),
        );
        let oversized_outcome = pool
            .call(oversized_req, timeout, &coordinator, None, None)
            .await;
        assert!(matches!(
            oversized_outcome,
            Err(MuxCallError::NotSent(ref e))
                if e.detail_code.as_deref() == Some("ipc_frame_too_large")
        ));

        let follow_up = pool
            .call(
                rpc_req(3, "still_alive", &serde_json::json!({ "blob": "ok" })),
                timeout,
                &coordinator,
                None,
                None,
            )
            .await
            .map_err(|e| format!("follow-up mux call failed: {e:?}"))?;
        assert_eq!(follow_up.request_id, 3);
        let follow_up_payload: serde_json::Value = serde_json::from_str(follow_up.payload.get())?;
        assert_eq!(
            follow_up_payload
                .get("method")
                .and_then(serde_json::Value::as_str),
            Some("still_alive")
        );
        assert_eq!(accepts.load(Ordering::SeqCst), 1);

        pool.close_now();
        server.abort();
        Ok(())
    }

    #[tokio::test]
    async fn single_shot_roundtrips_pre_encoded_request() -> TestResult {
        let dir = tempfile::tempdir()?;
        let endpoint = format!("{}/single.sock", dir.path().display());
        let server = spawn_single_shot_server(&endpoint)?;
        let pool = IpcMuxPool::new(endpoint);
        let coordinator = RelaunchCoordinator::default();

        let resp = pool
            .call(
                rpc_req(42, "legacy_ping", &serde_json::json!({ "k": "v" })),
                Duration::from_secs(5),
                &coordinator,
                None,
                None,
            )
            .await
            .map_err(|e| format!("single-shot fallback call failed: {e:?}"))?;
        assert_eq!(resp.request_id, 42);
        assert!(resp.error.is_none());
        let resp_payload: serde_json::Value = serde_json::from_str(resp.payload.get())?;
        assert_eq!(
            resp_payload
                .get("method")
                .and_then(serde_json::Value::as_str),
            Some("legacy_ping")
        );
        assert_eq!(
            resp_payload
                .get("params")
                .and_then(|p| p.get("k"))
                .and_then(serde_json::Value::as_str),
            Some("v")
        );

        pool.close_now();
        server.abort();
        Ok(())
    }

    fn mock_boot_snapshot_bytes() -> BistreResult<Vec<u8>> {
        let snap = bistre_protocol::BootSnapshot {
            health: bistre_protocol::AppHealthSnapshot {
                core_version: crate::CORE_VERSION.to_owned(),
                schema_version: 1,
                wal_mode_active: true,
                thread_count: 300,
                node_count: 600,
                active_runs: 0,
                status_key: DiagnosticKey::Ok,
                vault_state: bistre_protocol::VaultState::Unlocked,
                vault_detail: None,
            },
            settings: bistre_protocol::AppSettings::default(),
            providers: Vec::new(),
            assistants: Vec::new(),
            threads: Vec::new(),
            ui_prefs: bistre_protocol::UiPrefsRecord::default(),
            default_models: bistre_protocol::DefaultModelsPrefs::default(),
            active_thread_id: None,
            active_nodes: Vec::new(),
            active_has_earlier_nodes: false,
            active_thread_spend_micros: None,
            active_pending_steering: Vec::new(),
            active_context_start_pin: None,
            active_checkpoints: Vec::new(),
            active_draft: None,
            active_render_projection: None,
            active_history_rev: 0,
            active_pinned_node_ids: Vec::new(),
            active_pinned_nodes: Vec::new(),
            active_reply_prefill: None,
            active_spend_limit_micros: None,
            active_excluded_node_ids: Vec::new(),
            active_persistent_override: None,
            active_todos: Vec::new(),
            active_background_tasks: Vec::new(),
            active_goal: None,
            event_cursor: 7,
        };
        bistre_protocol::encode_boot_snapshot_ui(&snap)
    }

    fn spawn_warm_desktop_daemon(
        endpoint: &str,
        mux_opens: Arc<AtomicUsize>,
    ) -> Result<tokio::task::JoinHandle<()>, Box<dyn std::error::Error>> {
        use crate::client::IPC_MUX_BOOT;
        use crate::locks::SUBSCRIBE_EVENTS;

        let boot_bytes = mock_boot_snapshot_bytes()?;
        prepare_unix_socket_dir(endpoint)?;
        let listener = tokio::net::UnixListener::bind(endpoint)?;
        Ok(crate::task_spawn::spawn_erased(async move {
            while let Ok((mut stream, _)) = listener.accept().await {
                let mux_opens = Arc::clone(&mux_opens);
                let boot_bytes = boot_bytes.clone();
                crate::task_spawn::spawn_erased(async move {
                    let Ok(req) = read_ipc_frame::<_, DaemonRpcRequest>(&mut stream).await else {
                        return;
                    };
                    if req.method == SUBSCRIBE_EVENTS {
                        tokio::time::sleep(Duration::from_secs(30)).await;
                        return;
                    }
                    if req.method == IPC_MUX_BOOT {
                        mux_opens.fetch_add(1, Ordering::SeqCst);
                        let resp = DaemonRpcResponse::ok_binary(
                            req.request_id,
                            bistre_protocol::BinaryRpcPayload::BootSnapshotBytes(boot_bytes),
                        );
                        if write_ipc_frame(&mut stream, &resp).await.is_err() {
                            return;
                        }
                        while let Ok(rpc) = read_ipc_frame::<_, DaemonRpcRequest>(&mut stream).await
                        {
                            let resp = DaemonRpcResponse::ok_json(
                                rpc.request_id,
                                serde_json::value::to_raw_value(
                                    &serde_json::json!({ "ok": true, "method": rpc.method }),
                                )
                                .unwrap_or_else(|_| Box::default()),
                            );
                            if write_ipc_frame(&mut stream, &resp).await.is_err() {
                                break;
                            }
                        }
                    }
                });
            }
        }))
    }

    #[tokio::test]
    async fn warm_open_desktop_prewarms_mux() -> TestResult {
        let dir = tempfile::tempdir()?;
        let canon = crate::client::canonical_data_dir(dir.path());
        let endpoint = crate::client::daemon_ipc_endpoint(&canon);
        let mux_opens = Arc::new(AtomicUsize::new(0));
        let server = spawn_warm_desktop_daemon(&endpoint, Arc::clone(&mux_opens))?;

        let client = crate::raw_client::IpcRawClient::open_desktop(dir.path(), None).await?;
        assert!(
            !dir.path().join("daemon.start.lock").try_exists()?,
            "warm daemon fast path must not create daemon.start.lock"
        );
        assert_eq!(
            mux_opens.load(Ordering::SeqCst),
            1,
            "open_desktop must pre-warm the multiplexed stream concurrently with subscribe_events"
        );
        let health = client.take_cached_health();
        assert_eq!(health.map(|h| h.thread_count), Some(300));

        let raw_reply = client.call_raw_json("health", "null").await?;
        let reply: serde_json::Value = serde_json::from_str(&raw_reply)?;
        assert_eq!(
            reply.get("ok").and_then(serde_json::Value::as_bool),
            Some(true)
        );
        assert_eq!(
            mux_opens.load(Ordering::SeqCst),
            1,
            "first RPC must reuse the pre-warmed multiplexed stream"
        );

        client.shutdown().await;
        server.abort();
        Ok(())
    }

    #[tokio::test]
    async fn call_raw_json_roundtrips_verbatim_rejects_bad_params() -> TestResult {
        let dir = tempfile::tempdir()?;
        let canon = crate::client::canonical_data_dir(dir.path());
        let endpoint = crate::client::daemon_ipc_endpoint(&canon);
        let mux_opens = Arc::new(AtomicUsize::new(0));
        let server = spawn_warm_desktop_daemon(&endpoint, Arc::clone(&mux_opens))?;

        let client = crate::raw_client::IpcRawClient::open_desktop(dir.path(), None).await?;
        let raw = client.call_raw_json("list_threads", "[]").await?;
        let parsed: serde_json::Value = serde_json::from_str(&raw)?;
        assert_eq!(
            parsed.get("ok").and_then(serde_json::Value::as_bool),
            Some(true)
        );
        assert_eq!(
            parsed.get("method").and_then(serde_json::Value::as_str),
            Some("list_threads")
        );

        let err = client
            .call_raw_json("list_threads", "{not-json")
            .await
            .err()
            .ok_or("malformed params_json must fail closed")?;
        assert_eq!(err.key, DiagnosticKey::InvalidInput);
        assert_eq!(err.detail_code.as_deref(), Some("rpc_params"));
        assert_eq!(
            mux_opens.load(Ordering::SeqCst),
            1,
            "raw_json calls and local validation errors must preserve the warm mux connection"
        );

        client.shutdown().await;
        server.abort();
        Ok(())
    }

    #[test]
    fn bistre_ipc_client_has_no_base64_dependency() {
        let manifest = include_str!("../Cargo.toml");
        assert!(
            !manifest.contains("base64"),
            "bistre-ipc-client must not re-introduce base64 dependency"
        );
    }

    fn handle_binary_mock_rpc(
        req: &DaemonRpcRequest,
        clip_toggle: &AtomicUsize,
    ) -> DaemonRpcResponse {
        use bistre_protocol::{BinaryRpcPayload, encode_linux_clipboard, encode_opt_raw_bytes};
        let id = req.request_id;
        match req.method.as_str() {
            "synthesize_speech" => {
                DaemonRpcResponse::ok_binary(id, BinaryRpcPayload::RawBytes(vec![0xAA, 0xBB, 0xCC]))
            }
            "get_checkpoint_blob" => {
                let is_some = req.params.get().contains("cp-some");
                match encode_opt_raw_bytes(is_some.then_some(b"blob-bytes".as_slice())) {
                    Ok(encoded) => {
                        DaemonRpcResponse::ok_binary(id, BinaryRpcPayload::OptRawBytes(encoded))
                    }
                    Err(err) => DaemonRpcResponse::from_error(id, err),
                }
            }
            "transcribe_dictation_audio" => {
                let len = req.binary_body.as_ref().map_or(0, Vec::len);
                let raw = serde_json::value::to_raw_value(&format!("wav:{len}"))
                    .unwrap_or_else(|_| Box::default());
                DaemonRpcResponse::ok_json(id, raw)
            }
            "send_live_voice_pcm_chunk" => {
                let has_pcm = req.binary_body.as_deref() == Some(&[1_u8, 2, 3, 4][..]);
                let has_sid = req.params.get() == r#"["sid-1"]"#;
                if has_pcm && has_sid {
                    DaemonRpcResponse::ok_json(id, Box::default())
                } else {
                    DaemonRpcResponse::from_error(
                        id,
                        bistre_protocol::BistreError::with_detail(
                            bistre_protocol::DiagnosticKey::InvalidInput,
                            "bad_pcm_mock",
                        ),
                    )
                }
            }
            "_host_linux_clipboard" => {
                let with_png = clip_toggle.fetch_add(1, Ordering::SeqCst) == 0;
                let files = vec!["/tmp/doc.txt".to_owned()];
                match encode_linux_clipboard(&files, with_png.then_some(b"\x89PNG".as_slice())) {
                    Ok(encoded) => DaemonRpcResponse::ok_binary(
                        id,
                        BinaryRpcPayload::LinuxClipboardBytes(encoded),
                    ),
                    Err(err) => DaemonRpcResponse::from_error(id, err),
                }
            }
            _ => DaemonRpcResponse::ok_json(id, Box::default()),
        }
    }

    #[tokio::test]
    async fn raw_client_binary_rpcs_roundtrip_without_base64() -> TestResult {
        use crate::locks::SUBSCRIBE_EVENTS;
        use bistre_protocol::BinaryRpcPayload;

        let dir = tempfile::tempdir()?;
        let canon = crate::client::canonical_data_dir(dir.path());
        let endpoint = crate::client::daemon_ipc_endpoint(&canon);
        let boot_bytes = mock_boot_snapshot_bytes()?;
        prepare_unix_socket_dir(&endpoint)?;
        let listener = tokio::net::UnixListener::bind(&endpoint)?;
        let clip_toggle = Arc::new(AtomicUsize::new(0));
        let server = crate::task_spawn::spawn_erased(async move {
            while let Ok((mut stream, _)) = listener.accept().await {
                let clip_toggle = Arc::clone(&clip_toggle);
                let boot_bytes = boot_bytes.clone();
                crate::task_spawn::spawn_erased(async move {
                    let Ok(first) = read_ipc_frame::<_, DaemonRpcRequest>(&mut stream).await else {
                        return;
                    };
                    if first.method == SUBSCRIBE_EVENTS {
                        tokio::time::sleep(Duration::from_secs(30)).await;
                        return;
                    }
                    if first.method == crate::client::IPC_MUX_BOOT {
                        let ack = DaemonRpcResponse::ok_binary(
                            first.request_id,
                            BinaryRpcPayload::BootSnapshotBytes(boot_bytes),
                        );
                        if write_ipc_frame(&mut stream, &ack).await.is_err() {
                            return;
                        }
                        while let Ok(req) = read_ipc_frame::<_, DaemonRpcRequest>(&mut stream).await
                        {
                            let resp = handle_binary_mock_rpc(&req, &clip_toggle);
                            if write_ipc_frame(&mut stream, &resp).await.is_err() {
                                break;
                            }
                        }
                    }
                });
            }
        });

        let client = crate::raw_client::IpcRawClient::open_desktop(dir.path(), None).await?;
        let tts = client
            .call_raw_bytes("synthesize_speech", r#"["p","m","hi",null]"#)
            .await?;
        assert_eq!(tts, vec![0xAA, 0xBB, 0xCC]);
        assert_eq!(
            client
                .call_opt_raw_bytes("get_checkpoint_blob", r#"["cp-some"]"#)
                .await?,
            Some(b"blob-bytes".to_vec())
        );
        assert_eq!(
            client
                .call_opt_raw_bytes("get_checkpoint_blob", r#"["cp-none"]"#)
                .await?,
            None
        );
        assert_eq!(
            client.transcribe_dictation_audio(b"RIFF\x00\xFF").await?,
            "wav:6"
        );
        client
            .send_live_voice_pcm_chunk("sid-1", &[1, 2, 3, 4])
            .await?;
        assert_eq!(
            client.linux_clipboard_attachments().await?,
            (vec!["/tmp/doc.txt".to_owned()], Some(b"\x89PNG".to_vec()))
        );
        assert_eq!(
            client.linux_clipboard_attachments().await?,
            (vec!["/tmp/doc.txt".to_owned()], None)
        );

        client.shutdown().await;
        server.abort();
        Ok(())
    }

    #[tokio::test]
    async fn daemon_restart_reaps_peer_tasks_recovers_stale_socket() -> TestResult {
        let dir = tempfile::tempdir()?;
        let endpoint = format!("{}/mux-restart.sock", dir.path().display());
        prepare_unix_socket_dir(&endpoint)?;
        let listener1 = tokio::net::UnixListener::bind(&endpoint)?;
        let server1 = crate::task_spawn::spawn_erased(async move {
            let Ok((mut stream, _)) = listener1.accept().await else {
                return;
            };
            let Ok(open_req) = read_ipc_frame::<_, DaemonRpcRequest>(&mut stream).await else {
                return;
            };
            let ack = DaemonRpcResponse::ok_json(open_req.request_id, Box::default());
            if write_ipc_frame(&mut stream, &ack).await.is_err() {
                return;
            }
            while let Ok(req) = read_ipc_frame::<_, DaemonRpcRequest>(&mut stream).await {
                let resp = DaemonRpcResponse::ok_json(req.request_id, Box::default());
                if write_ipc_frame(&mut stream, &resp).await.is_err() {
                    break;
                }
            }
        });

        let pool = IpcMuxPool::new(endpoint.clone());
        let coordinator = RelaunchCoordinator::default();
        let make_req = |request_id| DaemonRpcRequest {
            protocol_version: IPC_PROTOCOL_VERSION,
            request_id,
            method: "ping".to_owned(),
            params: Box::default(),
            binary_body: None,
        };
        let r1 = pool
            .call(
                make_req(1),
                Duration::from_secs(2),
                &coordinator,
                None,
                None,
            )
            .await
            .map_err(|e| format!("initial call failed: {e:?}"))?;
        assert_eq!(r1.request_id, 1);
        let first_conn = pool
            .active_conn
            .lock()
            .clone()
            .ok_or("expected active mux conn")?;

        // Simulate daemon restart: abort old server (closing its stream), replace socket.
        server1.abort();
        drop(server1.await);
        drop(std::fs::remove_file(&endpoint));
        let accepts2 = Arc::new(AtomicUsize::new(0));
        let server2 = spawn_mux_echo_server(&endpoint, Arc::clone(&accepts2))?;

        // Wait briefly for both reader and writer tasks to observe EOF and exit cleanly.
        let mut reaped = false;
        for _ in 0..50 {
            if first_conn.tasks_finished() {
                reaped = true;
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        assert!(
            reaped,
            "both reader and writer mux tasks must exit promptly after daemon restart"
        );

        let r2 = pool
            .call(
                make_req(2),
                Duration::from_secs(2),
                &coordinator,
                None,
                None,
            )
            .await
            .map_err(|e| format!("post-restart call failed: {e:?}"))?;
        assert_eq!(r2.request_id, 2);
        assert!(accepts2.load(Ordering::SeqCst) >= 1);

        pool.close_now();
        server2.abort();
        Ok(())
    }

    #[tokio::test]
    async fn cancelling_inflight_call_cleans_pending_preserves_conn() -> TestResult {
        let dir = tempfile::tempdir()?;
        let endpoint = format!("{}/mux-cancel.sock", dir.path().display());
        prepare_unix_socket_dir(&endpoint)?;
        let listener = tokio::net::UnixListener::bind(&endpoint)?;
        let server = crate::task_spawn::spawn_erased(async move {
            let Ok((mut stream, _)) = listener.accept().await else {
                return;
            };
            let Ok(open_req) = read_ipc_frame::<_, DaemonRpcRequest>(&mut stream).await else {
                return;
            };
            let ack = DaemonRpcResponse::ok_json(open_req.request_id, Box::default());
            if write_ipc_frame(&mut stream, &ack).await.is_err() {
                return;
            }
            // Hold request 10 without replying, then answer request 11 immediately.
            let Ok(_slow) = read_ipc_frame::<_, DaemonRpcRequest>(&mut stream).await else {
                return;
            };
            let Ok(fast) = read_ipc_frame::<_, DaemonRpcRequest>(&mut stream).await else {
                return;
            };
            let resp = DaemonRpcResponse::ok_json(fast.request_id, Box::default());
            if write_ipc_frame(&mut stream, &resp).await.is_err() {
                tracing::debug!("cancel test write failed");
            }
        });

        let pool = IpcMuxPool::new(endpoint);
        let coordinator = RelaunchCoordinator::default();
        let slow_req = DaemonRpcRequest {
            protocol_version: IPC_PROTOCOL_VERSION,
            request_id: 10,
            method: "slow".to_owned(),
            params: Box::default(),
            binary_body: None,
        };
        let cancelled = tokio::time::timeout(
            Duration::from_millis(50),
            pool.call(slow_req, Duration::from_secs(5), &coordinator, None, None),
        )
        .await;
        assert!(
            cancelled.is_err(),
            "outer timeout must cancel inflight call"
        );

        let conn = pool
            .active_conn
            .lock()
            .clone()
            .ok_or("expected active mux conn")?;
        assert!(
            conn.pending.lock().is_empty(),
            "PendingGuard must remove cancelled request_id immediately"
        );

        let fast_req = DaemonRpcRequest {
            protocol_version: IPC_PROTOCOL_VERSION,
            request_id: 11,
            method: "fast".to_owned(),
            params: Box::default(),
            binary_body: None,
        };
        let r = pool
            .call(fast_req, Duration::from_secs(2), &coordinator, None, None)
            .await
            .map_err(|e| format!("subsequent call failed: {e:?}"))?;
        assert_eq!(r.request_id, 11);

        pool.close_now();
        server.abort();
        Ok(())
    }

    #[tokio::test]
    async fn flapping_daemon_exhausts_bounded_connect_attempts() -> TestResult {
        let dir = tempfile::tempdir()?;
        let endpoint = format!("{}/mux-flap.sock", dir.path().display());
        prepare_unix_socket_dir(&endpoint)?;
        let listener = tokio::net::UnixListener::bind(&endpoint)?;
        let accepts = Arc::new(AtomicUsize::new(0));
        let accepts_bg = Arc::clone(&accepts);
        let server = crate::task_spawn::spawn_erased(async move {
            while let Ok((stream, _)) = listener.accept().await {
                accepts_bg.fetch_add(1, Ordering::SeqCst);
                drop(stream);
            }
        });

        let pool = IpcMuxPool::new(endpoint);
        let coordinator = RelaunchCoordinator::default();
        let req = DaemonRpcRequest {
            protocol_version: IPC_PROTOCOL_VERSION,
            request_id: 99,
            method: "ping".to_owned(),
            params: Box::default(),
            binary_body: None,
        };
        let res = pool
            .call(req, Duration::from_secs(2), &coordinator, None, None)
            .await;
        assert!(matches!(res, Err(MuxCallError::NotSent(_))));
        assert!(accepts.load(Ordering::SeqCst) <= MAX_MUX_CONNECT_ATTEMPTS);

        pool.close_now();
        server.abort();
        Ok(())
    }
}
