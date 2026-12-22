//! Unit tests for [`IpcMuxPool`] (`R2-E4`, `R2-F4`).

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
        params: serde_json::json!({ "key": huge }),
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
async fn close_now_tears_down_active_conn_even_when_conn_mutex_is_held() {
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
        payload: serde_json::Value::Bool(true),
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
        payload: serde_json::json!({ "ok": true }),
        error: None,
    };
    if write_ipc_frame(&mut stream, &ok_resp).await.is_err() {
        tracing::debug!("mock mux server write failed");
    }
}

#[cfg(unix)]
#[tokio::test]
async fn mux_connection_survives_unknown_diagnostic_key_without_closing()
-> Result<(), Box<dyn std::error::Error>> {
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
        params: serde_json::Value::Null,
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
    assert_eq!(resp2.payload, serde_json::json!({ "ok": true }));

    pool.close_now();
    server.abort();
    Ok(())
}
