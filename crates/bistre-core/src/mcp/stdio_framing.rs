//! Bounded stdio line framing and JSON-RPC 2.0 stdout demuxing for MCP child processes.

use bistre_protocol::ThinDeserialize;
use std::borrow::Cow;
use std::sync::Arc;

use bistre_protocol::{BistreResult, lock_or_recover};
use serde::de::IgnoredAny;
use serde_json::value::RawValue;
use tokio::io::{AsyncBufReadExt, BufReader};
use tokio::sync::mpsc;

use crate::mcp::mcp_wire::JsonRpcResponse;
use crate::mcp::stdio_io::{
    MAX_STDIO_LINE_BYTES, STDIO_WRITE_TIMEOUT, SharedTransport, WriterCmd, stdio_err,
};
use bistre_platform::process_util::ContainedStdout;

pub(super) const MAX_QUARANTINED_STDOUT_LINES: usize = 64;

#[derive(Default, ThinDeserialize)]
#[thin_serde(default, bound(deserialize = "'de: 'a"))]
struct StdioEnvelope<'a> {
    #[thin_serde(borrow)]
    method: Option<&'a RawValue>,
    #[thin_serde(borrow)]
    id: Option<&'a RawValue>,
}

pub(super) async fn run_reader_task(
    mut stdout: BufReader<ContainedStdout>,
    writer_tx: mpsc::Sender<WriterCmd>,
    shared: Arc<SharedTransport>,
) {
    let mut raw = Vec::new();
    loop {
        raw.clear();
        match read_bounded_line(&mut stdout, &mut raw).await {
            Ok(true) => {
                let line = String::from_utf8_lossy(&raw);
                let trimmed = line.trim();
                if trimmed.is_empty() {
                    continue;
                }
                if !handle_stdout_line(trimmed, &writer_tx, &shared).await {
                    shared.fail_all("mcp_stdio_write", true);
                    break;
                }
            }
            Ok(false) => {
                shared.fail_all("mcp_stdio_eof", true);
                break;
            }
            Err(err) => {
                let code = err.detail_code.as_deref().unwrap_or("mcp_stdio_read");
                shared.fail_all(code, true);
                break;
            }
        }
    }
}

fn quarantine_line(shared: &SharedTransport, trimmed: &str) {
    let mut q = lock_or_recover(&shared.quarantined_stdout, "mcp_stdio_quarantine");
    if q.len() < MAX_QUARANTINED_STDOUT_LINES {
        q.push(trimmed.to_owned());
    }
}

/// Returns `true` only when `raw_id` is a valid JSON-RPC 2.0 request ID (string or integer).
fn is_valid_jsonrpc_request_id(raw_id: &str) -> bool {
    let trimmed = raw_id.trim();
    if trimmed.is_empty() {
        return false;
    }
    if trimmed.starts_with('"') {
        return serde_json::from_str::<Cow<'_, str>>(trimmed).is_ok();
    }
    trimmed.parse::<i64>().is_ok() || trimmed.parse::<u64>().is_ok()
}

async fn reply_to_server_request(
    req_id: &RawValue,
    method: &str,
    writer_tx: &mpsc::Sender<WriterCmd>,
    shared: &SharedTransport,
    trimmed: &str,
) -> bool {
    let raw_id = req_id.get().trim();
    if !is_valid_jsonrpc_request_id(raw_id) {
        quarantine_line(shared, trimmed);
        return true;
    }
    let line = if method == "ping" {
        format!("{{\"jsonrpc\":\"2.0\",\"id\":{raw_id},\"result\":{{}}}}\n")
    } else {
        format!(
            "{{\"jsonrpc\":\"2.0\",\"id\":{raw_id},\"error\":{{\"code\":-32601,\"message\":\"Method not found\"}}}}\n"
        )
    };
    tokio::time::timeout(STDIO_WRITE_TIMEOUT, writer_tx.send(WriterCmd::Line(line)))
        .await
        .is_ok_and(|res| res.is_ok())
}

fn route_response_line(env: &StdioEnvelope<'_>, trimmed: &str, shared: &SharedTransport) {
    let Some(id) = env
        .id
        .and_then(|raw| crate::ok_opt(raw.get().trim().parse::<u64>()))
    else {
        return;
    };
    let Some(tx) = lock_or_recover(&shared.pending, "mcp_stdio_pending").remove(&id) else {
        return;
    };
    let outcome = match serde_json::from_str::<JsonRpcResponse>(trimmed) {
        Ok(resp) => resp.into_result(),
        Err(err) => {
            tracing::warn!(%err, request_id = id, "mcp stdio response failed json decode");
            Err(stdio_err("mcp_json"))
        }
    };
    drop(tx.send(outcome));
}

pub(super) async fn handle_stdout_line(
    trimmed: &str,
    writer_tx: &mpsc::Sender<WriterCmd>,
    shared: &SharedTransport,
) -> bool {
    if !trimmed.starts_with('{') {
        if serde_json::from_str::<IgnoredAny>(trimmed).is_err() {
            quarantine_line(shared, trimmed);
        }
        return true;
    }
    let Ok(env) = serde_json::from_str::<StdioEnvelope<'_>>(trimmed) else {
        quarantine_line(shared, trimmed);
        return true;
    };
    if let Some(raw_method) = env.method {
        let Some(method) = crate::ok_opt(serde_json::from_str::<Cow<'_, str>>(raw_method.get()))
        else {
            quarantine_line(shared, trimmed);
            return true;
        };
        if method.as_ref() == "notifications/tools/list_changed" {
            crate::mcp_refresh::note_list_changed(&shared.server_id);
        }
        if let Some(req_id) = env.id {
            return reply_to_server_request(req_id, method.as_ref(), writer_tx, shared, trimmed)
                .await;
        }
        return true;
    }
    route_response_line(&env, trimmed, shared);
    true
}

pub(super) async fn read_bounded_line<R: tokio::io::AsyncRead + Unpin>(
    stdout: &mut BufReader<R>,
    out: &mut Vec<u8>,
) -> BistreResult<bool> {
    loop {
        let buf = stdout
            .fill_buf()
            .await
            .map_err(|_| stdio_err("mcp_stdio_read"))?;
        if buf.is_empty() {
            return Ok(!out.is_empty());
        }
        let (take, done) = buf
            .iter()
            .position(|&b| b == b'\n')
            .map_or((buf.len(), false), |pos| (pos + 1, true));
        let max_len = if done {
            MAX_STDIO_LINE_BYTES.saturating_add(1)
        } else {
            MAX_STDIO_LINE_BYTES
        };
        if out.len().saturating_add(take) > max_len {
            return Err(stdio_err("mcp_stdio_line_too_long"));
        }
        out.extend_from_slice(buf.get(..take).unwrap_or(buf));
        stdout.consume(take);
        if done {
            out.pop();
            return Ok(true);
        }
    }
}
