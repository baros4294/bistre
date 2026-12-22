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
