//! Unit tests for `mcp_listen`.

use std::sync::atomic::{AtomicUsize, Ordering};

use super::*;
use crate::test_support::{MockServer, Scripted};

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn server(url: String) -> McpServerConfig {
    McpServerConfig {
        id: "listen".to_owned(),
        name: "listen".to_owned(),
        transport: "http".to_owned(),
        command: String::new(),
        args: Vec::new(),
        url,
        enabled: true,
        env: std::collections::BTreeMap::new(),
        env_secret_keys: Vec::new(),
        auth_mode: String::new(),
    }
}

fn event(msg: &Value) -> String {
    format!("data: {msg}\n\n")
}

#[tokio::test]
async fn a_listen_stream_reports_each_tool_list_change() -> TestResult {
    let ack = serde_json::json!({"jsonrpc": "2.0", "method": "notifications/subscriptions/acknowledged",
        "params": {"_meta": {"io.modelcontextprotocol/subscriptionId": 1}, "notifications": {"toolsListChanged": true}}});
    let change = serde_json::json!({"jsonrpc": "2.0", "method": "notifications/tools/list_changed",
        "params": {"_meta": {"io.modelcontextprotocol/subscriptionId": 1}}});
    let body = format!("{}{}{}", event(&ack), event(&change), event(&change));
    let mock = MockServer::start(vec![Scripted::sse(body).then_hang()]).await?;
    let srv = server(format!("{}/mcp", mock.base()));
    let changes = AtomicUsize::new(0);
    let count = || {
        changes.fetch_add(1, Ordering::SeqCst);
    };
    let transport = McpHttpTransport::new();
    let mut last_id = None;
    let read = listen_once(&transport, &srv, None, &mut last_id, &count);
    let stalled = tokio::time::timeout(Duration::from_secs(2), read).await;
    assert!(stalled.is_err(), "the stream stays open");
    assert_eq!(changes.load(Ordering::SeqCst), 2);
    let sent = mock.finish().await;
    let req = sent.first().ok_or("no request")?;
    assert_eq!(req.header("mcp-method"), Some("subscriptions/listen"));
    let body = req.body_json()?;
    assert_eq!(
        body.get("method").and_then(Value::as_str),
        Some("subscriptions/listen")
    );
    assert_eq!(
        body.pointer("/params/notifications"),
        Some(&serde_json::json!({"toolsListChanged": true}))
    );
    assert!(
        body.pointer("/params/_meta/io.modelcontextprotocol~1protocolVersion")
            .is_some_and(Value::is_string)
    );
    Ok(())
}

#[tokio::test]
async fn a_server_without_tool_list_changes_declines() -> TestResult {
    let ack = serde_json::json!({"jsonrpc": "2.0", "method": "notifications/subscriptions/acknowledged",
        "params": {"notifications": {}}});
    let refusal = serde_json::json!({"jsonrpc": "2.0", "id": 1,
        "error": {"code": -32601, "message": "Method not found"}});
    let mock = MockServer::start(vec![
        Scripted::sse(event(&ack)).then_hang(),
        Scripted::json(200, &refusal),
        Scripted::status(404),
    ])
    .await?;
    let srv = server(format!("{}/mcp", mock.base()));
    let transport = McpHttpTransport::new();
    let never = || {};
    let mut last_id = None;
    for _ in 0..3 {
        let end = tokio::time::timeout(
            Duration::from_secs(5),
            listen_once(&transport, &srv, None, &mut last_id, &never),
        )
        .await??;
        assert_eq!(end, StreamEnd::Declined);
    }
    mock.finish().await;
    Ok(())
}

#[tokio::test]
async fn trailing_eof_sse_event_is_flushed_via_framer_finish() -> TestResult {
    let ack = serde_json::json!({"jsonrpc": "2.0", "method": "notifications/subscriptions/acknowledged",
        "params": {"notifications": {"toolsListChanged": true}}});
    let change =
        serde_json::json!({"jsonrpc": "2.0", "method": "notifications/tools/list_changed"});
    // Deliberately omit trailing blank line on the final event so only `framer.finish()` delivers it.
    let body = format!("{}data: {change}", event(&ack));
    let mock = MockServer::start(vec![Scripted::sse(body)]).await?;
    let srv = server(format!("{}/mcp", mock.base()));
    let changes = AtomicUsize::new(0);
    let mut last_id = None;
    let end = listen_once(&McpHttpTransport::new(), &srv, None, &mut last_id, &|| {
        changes.fetch_add(1, Ordering::SeqCst);
    })
    .await?;
    assert_eq!(end, StreamEnd::Ended);
    assert_eq!(changes.load(Ordering::SeqCst), 1);
    mock.finish().await;
    Ok(())
}

#[tokio::test]
async fn unauthorized_status_triggers_oauth_refresh_variant_instead_of_declined() -> TestResult {
    let mock = MockServer::start(vec![Scripted::status(401)]).await?;
    let srv = server(format!("{}/mcp", mock.base()));
    let mut last_id = None;
    let end = listen_once(
        &McpHttpTransport::new(),
        &srv,
        Some("stale-tok"),
        &mut last_id,
        &|| {},
    )
    .await?;
    assert_eq!(end, StreamEnd::Unauthorized);
    mock.finish().await;
    Ok(())
}

#[tokio::test(start_paused = true)]
async fn change_debouncer_coalesces_burst_within_window() {
    let (tx, rx) = tokio::sync::mpsc::channel(16);
    let fires = Arc::new(AtomicUsize::new(0));
    let fires_bg = Arc::clone(&fires);
    let handle = crate::task_spawn::spawn_erased(run_change_debouncer(
        rx,
        LIST_CHANGED_DEBOUNCE,
        LIST_CHANGED_MAX_WAIT,
        move || {
            fires_bg.fetch_add(1, Ordering::SeqCst);
        },
    ));
    for _ in 0..4 {
        assert!(tx.send(()).await.is_ok());
        tokio::time::advance(Duration::from_millis(50)).await;
        tokio::task::yield_now().await;
    }
    assert_eq!(fires.load(Ordering::SeqCst), 0);
    tokio::time::advance(Duration::from_millis(260)).await;
    tokio::task::yield_now().await;
    assert_eq!(fires.load(Ordering::SeqCst), 1);
    drop(tx);
    assert!(handle.await.is_ok());
}

#[test]
fn listen_backoff_state_machine_resets_after_steady_and_declines_at_threshold() {
    use crate::mcp::mcp_listen_wire::{
        LISTEN_RETRY_MAX, LISTEN_RETRY_MIN, LISTEN_STEADY, ListenAction, ListenBackoffState,
        MAX_LISTEN_FAILURES,
    };

    let mut state = ListenBackoffState::default();
    assert_eq!(
        state.on_outcome("srv", Ok(StreamEnd::Ended), Duration::from_secs(1)),
        ListenAction::RetryAfter(LISTEN_RETRY_MIN)
    );
    assert_eq!(
        state.on_outcome("srv", Ok(StreamEnd::Ended), Duration::from_secs(1)),
        ListenAction::RetryAfter(LISTEN_RETRY_MIN * 2)
    );
    // Steady connection resets retry delay back to LISTEN_RETRY_MIN.
    assert_eq!(
        state.on_outcome("srv", Ok(StreamEnd::Ended), LISTEN_STEADY),
        ListenAction::RetryAfter(LISTEN_RETRY_MIN)
    );
    assert_eq!(
        state.on_outcome("srv", Ok(StreamEnd::Unauthorized), Duration::ZERO),
        ListenAction::StopUnauthorized
    );
    let mut failing = ListenBackoffState::default();
    for attempt in 1..MAX_LISTEN_FAILURES {
        let action = failing.on_outcome("srv", Err(mcp_err("mcp_listen_read")), Duration::ZERO);
        let expected = LISTEN_RETRY_MIN
            .saturating_mul(1_u32.checked_shl(attempt - 1).unwrap_or(u32::MAX))
            .min(LISTEN_RETRY_MAX);
        assert_eq!(action, ListenAction::RetryAfter(expected));
    }
    assert_eq!(
        failing.on_outcome("srv", Err(mcp_err("mcp_listen_read")), Duration::ZERO),
        ListenAction::StopDeclined
    );
}

#[tokio::test]
async fn oversized_json_listen_response_fails_with_too_large() -> TestResult {
    let huge = "x".repeat(MAX_LISTEN_STREAM_BYTES + 64);
    let body = serde_json::json!({"jsonrpc": "2.0", "id": 1, "result": {"pad": huge}});
    let mock = MockServer::start(vec![Scripted::json(200, &body)]).await?;
    let srv = server(format!("{}/mcp", mock.base()));
    let mut last_id = None;
    let err = listen_once(&McpHttpTransport::new(), &srv, None, &mut last_id, &|| {})
        .await
        .err()
        .ok_or("oversized json listen response must fail")?;
    assert_eq!(err.detail_code.as_deref(), Some("mcp_listen_too_large"));
    mock.finish().await;
    Ok(())
}
