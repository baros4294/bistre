//! Property tests for bounded MCP stdio line framing and JSON-RPC stdout demuxing.

use std::collections::HashMap;
use std::sync::Mutex;
use std::sync::atomic::AtomicBool;

use proptest::prelude::*;
use tokio::io::BufReader;
use tokio::sync::mpsc;

use super::{MAX_QUARANTINED_STDOUT_LINES, SharedTransport, handle_stdout_line, read_bounded_line};

fn test_shared_transport() -> SharedTransport {
    SharedTransport {
        server_id: "prop-mcp".to_owned(),
        alive: AtomicBool::new(true),
        pending: Mutex::new(HashMap::new()),
        quarantined_stdout: Mutex::new(Vec::new()),
        child_state: Mutex::new(None),
    }
}

proptest! {
    /// Splitting newline-delimited payloads at arbitrary positions yields the exact lines
    /// without panicking or losing bytes.
    #[test]
    fn read_bounded_line_recovers_all_lines_without_panic(
        lines in prop::collection::vec(prop::collection::vec(any::<u8>().prop_filter("no newline", |&b| b != b'\n'), 0..128), 0..12),
    ) {
        let mut wire = Vec::new();
        for line in &lines {
            wire.extend_from_slice(line);
            wire.push(b'\n');
        }
        let rt = tokio::runtime::Builder::new_current_thread()
            .build()
            .map_err(|e| TestCaseError::fail(e.to_string()))?;
        let parsed = rt.block_on(async {
            let mut reader = BufReader::new(std::io::Cursor::new(wire));
            let mut out = Vec::new();
            let mut collected = Vec::new();
            loop {
                out.clear();
                match read_bounded_line(&mut reader, &mut out).await {
                    Ok(true) => collected.push(out.clone()),
                    Ok(false) => break,
                    Err(err) => return Err(err),
                }
            }
            Ok(collected)
        });
        let collected = parsed.map_err(|e| TestCaseError::fail(format!("{e:?}")))?;
        prop_assert_eq!(collected, lines);
    }

    /// Arbitrary stdout lines never panic `handle_stdout_line` and strictly bound quarantine growth.
    #[test]
    fn handle_stdout_line_bounds_quarantine_and_never_panics(
        lines in prop::collection::vec(".{0,160}", 1..80),
    ) {
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_time()
            .build()
            .map_err(|e| TestCaseError::fail(e.to_string()))?;
        let quarantine_len = rt.block_on(async {
            let shared = test_shared_transport();
            let (tx, mut rx) = mpsc::channel(128);
            for line in &lines {
                let _ok = handle_stdout_line(line.trim(), &tx, &shared).await;
                while rx.try_recv().is_ok() {}
            }
            bistre_protocol::lock_or_recover(&shared.quarantined_stdout, "prop_q").len()
        });
        prop_assert!(quarantine_len <= MAX_QUARANTINED_STDOUT_LINES);
    }
}

#[tokio::test]
async fn read_bounded_line_rejects_oversized_eof_without_newline()
-> Result<(), Box<dyn std::error::Error>> {
    let payload = vec![b'a'; super::MAX_STDIO_LINE_BYTES + 1];
    let mut reader = BufReader::new(std::io::Cursor::new(payload));
    let mut out = Vec::new();
    let err = read_bounded_line(&mut reader, &mut out)
        .await
        .err()
        .ok_or("oversized EOF line without newline must be rejected")?;
    assert_eq!(err.detail_code.as_deref(), Some("mcp_stdio_line_too_long"));
    Ok(())
}

#[tokio::test]
async fn handle_stdout_line_quarantines_malformed_method_and_invalid_request_id()
-> Result<(), Box<dyn std::error::Error>> {
    let shared = test_shared_transport();
    let (tx, mut rx) = mpsc::channel(8);

    assert!(handle_stdout_line(r#"{"method":123,"id":1}"#, &tx, &shared).await);
    assert!(handle_stdout_line(r#"{"method":"ping","id":{"bad":true}}"#, &tx, &shared).await);
    assert!(handle_stdout_line(r#"{"method":"ping","id":true}"#, &tx, &shared).await);
    assert!(handle_stdout_line(r#"{"method":"ping","id":null}"#, &tx, &shared).await);
    assert!(
        rx.try_recv().is_err(),
        "invalid requests must not emit replies"
    );

    let q = bistre_protocol::lock_or_recover(&shared.quarantined_stdout, "test_q");
    assert_eq!(q.len(), 3);
    Ok(())
}

#[tokio::test]
async fn handle_stdout_line_propagates_jsonrpc_error_to_pending_waiter()
-> Result<(), Box<dyn std::error::Error>> {
    let shared = test_shared_transport();
    let (writer_tx, _writer_rx) = mpsc::channel(8);
    let (resp_tx, resp_rx) = tokio::sync::oneshot::channel();
    bistre_protocol::lock_or_recover(&shared.pending, "test_pending").insert(42, resp_tx);

    let wire = r#"{"jsonrpc":"2.0","id":42,"error":{"code":-32602,"message":"bad args"}}"#;
    assert!(handle_stdout_line(wire, &writer_tx, &shared).await);

    let outcome = resp_rx.await?;
    let err = outcome
        .err()
        .ok_or("JSON-RPC error frame must fail waiter")?;
    assert_eq!(
        err.detail_code.as_deref(),
        Some("mcp_rpc_error_-32602;reason=bad args")
    );
    Ok(())
}
