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
