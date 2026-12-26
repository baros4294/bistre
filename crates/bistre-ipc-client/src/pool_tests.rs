//! Unit tests for [`IpcMuxPool`].

use super::*;

#[tokio::test]
async fn oversized_frame_fails_locally_without_dialing() {
    let pool = IpcMuxPool::new("tcp://127.0.0.1:1".to_owned());
    let coordinator = RelaunchCoordinator::default();
    let huge = "x".repeat(MAX_IPC_FRAME_BYTES + 128);
    let req = DaemonRpcRequest {
        protocol_version: IPC_PROTOCOL_VERSION,
        request_id: 1,
        method: "get_kv_meta".to_owned(),
        params: serde_json::value::to_raw_value(&serde_json::json!({ "key": huge }))
            .unwrap_or_else(|_| Box::default()),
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
    let (tx, _rx) = mpsc::channel(1);
    let alive = Arc::new(AtomicBool::new(true));
    let fake_conn = Arc::new(MuxConnection {
        outbound_tx: tx,
        pending: Arc::new(Mutex::new(HashMap::new())),
        alive: Arc::clone(&alive),
        reader_task: Mutex::new(Some(tokio::spawn(async {}))),
        writer_task: Mutex::new(Some(tokio::spawn(async {}))),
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
    use crate::framing::read_ipc_frame;

    let Ok((mut stream, _)) = listener.accept().await else {
        return;
    };
    let Ok(open_req) = read_ipc_frame::<_, DaemonRpcRequest>(&mut stream).await else {
        return;
    };
    let ack = DaemonRpcResponse {
        protocol_version: IPC_PROTOCOL_VERSION,
        request_id: open_req.request_id,
        payload: serde_json::value::to_raw_value(&true).unwrap_or_else(|_| Box::default()),
        error: None,
    };
    if write_ipc_frame(&mut stream, &ack).await.is_err() {
        return;
    }
    let Ok(req1) = read_ipc_frame::<_, DaemonRpcRequest>(&mut stream).await else {
        return;
    };
    let raw_unknown_resp = serde_json::json!({
        "protocol_version": IPC_PROTOCOL_VERSION,
        "request_id": req1.request_id,
        "payload": null,
        "error": { "key": "diag.future.feature", "detail_code": "future_code" }
    });
    if write_ipc_frame(&mut stream, &raw_unknown_resp)
        .await
        .is_err()
    {
        return;
    }
    let Ok(req2) = read_ipc_frame::<_, DaemonRpcRequest>(&mut stream).await else {
        return;
    };
    let ok_resp = DaemonRpcResponse {
        protocol_version: IPC_PROTOCOL_VERSION,
        request_id: req2.request_id,
        payload: serde_json::value::to_raw_value(&serde_json::json!({ "ok": true }))
            .unwrap_or_else(|_| Box::default()),
        error: None,
    };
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
    let server = tokio::spawn(serve_unknown_diag_then_ok(listener));

    let pool = IpcMuxPool::new(endpoint);
    let coordinator = RelaunchCoordinator::default();
    let make_req = |request_id| DaemonRpcRequest {
        protocol_version: IPC_PROTOCOL_VERSION,
        request_id,
        method: "health".to_owned(),
        params: Box::default(),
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
        Ok(tokio::spawn(async move {
            while let Ok((mut stream, _)) = listener.accept().await {
                accept_count.fetch_add(1, Ordering::SeqCst);
                tokio::spawn(async move {
                    let Ok(open_req) = read_ipc_frame::<_, DaemonRpcRequest>(&mut stream).await
                    else {
                        return;
                    };
                    if open_req.method != IPC_MUX_OPEN {
                        return;
                    }
                    let ack = DaemonRpcResponse {
                        protocol_version: IPC_PROTOCOL_VERSION,
                        request_id: open_req.request_id,
                        payload: Box::default(),
                        error: None,
                    };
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
                        let resp = DaemonRpcResponse {
                            protocol_version: IPC_PROTOCOL_VERSION,
                            request_id: req.request_id,
                            payload: serde_json::value::to_raw_value(&serde_json::json!({
                                "method": req.method,
                                "blob_len": blob_len,
                            }))
                            .unwrap_or_else(|_| Box::default()),
                            error: None,
                        };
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
        Ok(tokio::spawn(async move {
            while let Ok((mut stream, _)) = listener.accept().await {
                tokio::spawn(async move {
                    let Ok(req) = read_ipc_frame::<_, DaemonRpcRequest>(&mut stream).await else {
                        return;
                    };
                    let resp = if req.method == IPC_MUX_OPEN {
                        DaemonRpcResponse {
                            protocol_version: IPC_PROTOCOL_VERSION,
                            request_id: req.request_id,
                            payload: Box::default(),
                            error: Some(BistreError::with_detail(
                                DiagnosticKey::InvalidInput,
                                "unknown_rpc_method",
                            )),
                        }
                    } else {
                        DaemonRpcResponse {
                            protocol_version: IPC_PROTOCOL_VERSION,
                            request_id: req.request_id,
                            payload: serde_json::value::to_raw_value(&serde_json::json!({
                                "method": req.method,
                                "params": req.params,
                            }))
                            .unwrap_or_else(|_| Box::default()),
                            error: None,
                        }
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

    fn spawn_warm_desktop_daemon(
        endpoint: &str,
        mux_opens: Arc<AtomicUsize>,
    ) -> Result<tokio::task::JoinHandle<()>, Box<dyn std::error::Error>> {
        use crate::client::DAEMON_VERSION_PROBE;
        use crate::locks::SUBSCRIBE_EVENTS;

        prepare_unix_socket_dir(endpoint)?;
        let listener = tokio::net::UnixListener::bind(endpoint)?;
        Ok(tokio::spawn(async move {
            while let Ok((mut stream, _)) = listener.accept().await {
                let mux_opens = Arc::clone(&mux_opens);
                tokio::spawn(async move {
                    let Ok(req) = read_ipc_frame::<_, DaemonRpcRequest>(&mut stream).await else {
                        return;
                    };
                    if req.method == DAEMON_VERSION_PROBE {
                        let health = bistre_protocol::AppHealthSnapshot {
                            core_version: crate::CORE_VERSION.to_owned(),
                            schema_version: 1,
                            wal_mode_active: true,
                            thread_count: 300,
                            node_count: 600,
                            active_runs: 0,
                            status_key: DiagnosticKey::Ok,
                            vault_state: bistre_protocol::VaultState::Unlocked,
                            vault_detail: None,
                        };
                        let resp = DaemonRpcResponse {
                            protocol_version: IPC_PROTOCOL_VERSION,
                            request_id: req.request_id,
                            payload: serde_json::value::to_raw_value(&serde_json::json!({
                                "protocol_version": IPC_PROTOCOL_VERSION,
                                "core_version": crate::CORE_VERSION,
                                "health": health,
                            }))
                            .unwrap_or_else(|_| Box::default()),
                            error: None,
                        };
                        if let Err(err) = write_ipc_frame(&mut stream, &resp).await {
                            tracing::debug!(diagnostic = %err, "mock probe write failed");
                        }
                        return;
                    }
                    if req.method == SUBSCRIBE_EVENTS {
                        tokio::time::sleep(Duration::from_secs(30)).await;
                        return;
                    }
                    if req.method == IPC_MUX_OPEN {
                        mux_opens.fetch_add(1, Ordering::SeqCst);
                        let ack = DaemonRpcResponse {
                            protocol_version: IPC_PROTOCOL_VERSION,
                            request_id: req.request_id,
                            payload: serde_json::value::to_raw_value(&true)
                                .unwrap_or_else(|_| Box::default()),
                            error: None,
                        };
                        if write_ipc_frame(&mut stream, &ack).await.is_err() {
                            return;
                        }
                        while let Ok(rpc) = read_ipc_frame::<_, DaemonRpcRequest>(&mut stream).await
                        {
                            let resp = DaemonRpcResponse {
                                protocol_version: IPC_PROTOCOL_VERSION,
                                request_id: rpc.request_id,
                                payload: serde_json::value::to_raw_value(
                                    &serde_json::json!({ "ok": true, "method": rpc.method }),
                                )
                                .unwrap_or_else(|_| Box::default()),
                                error: None,
                            };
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

        let reply = client.call_raw("health", serde_json::Value::Null).await?;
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
    async fn call_raw_json_roundtrips_verbatim_and_rejects_bad_params() -> TestResult {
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
}
