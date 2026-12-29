//! Stdio MCP child-process transport (`D2-3`, `D2-6`):
//!
//! Spawns children exclusively via `process_util::{no_window_command, apply_user_env_overlay,
//! spawn_contained}` and drives stdin/stdout with dedicated background reader and writer tasks
//! plus JSON-RPC request-ID demuxing so caller cancellation never corrupts `BufReader` framing
//! and concurrent calls never head-of-line block.

use std::borrow::Cow;
use std::collections::{BTreeMap, HashMap};
use std::sync::atomic::{AtomicBool, AtomicI64, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use bistre_protocol::{BistreResult, lock_or_recover};
use serde::de::IgnoredAny;
use serde::{Deserialize, Serialize};
use serde_json::value::RawValue;
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::sync::{Notify, mpsc, oneshot};

use crate::mcp::mcp_cancel::CancellationToken;
use crate::mcp::mcp_wire::{JsonRpcNotification, JsonRpcRequest, JsonRpcResponse};
use crate::mcp::{MAX_MCP_HTTP_RESPONSE_BYTES, McpServerConfig};
use crate::process_util::{
    ChildContainment, ContainedChild, ContainedStderr, ContainedStdin, ContainedStdioConfig,
    ContainedStdout, apply_user_env_overlay, no_window_command, spawn_contained_with_stdio,
};
pub(crate) use crate::tool_spill::err_mcp as stdio_err;
use crate::{internal_err, invalid_input};

const MAX_QUARANTINED_STDOUT_LINES: usize = 64;
pub(crate) const MAX_STDIO_LINE_BYTES: usize = MAX_MCP_HTTP_RESPONSE_BYTES;
const MAX_PENDING_STDIO_REQUESTS: usize = 64;
const STDIO_WRITER_QUEUE: usize = 64;
pub(crate) const STDIO_SHUTDOWN_GRACE: Duration = Duration::from_secs(5);
/// Hard deadline for writing and flushing one JSON-RPC line to child stdin.
pub(crate) const STDIO_WRITE_TIMEOUT: Duration = Duration::from_secs(10);

type PendingMap = Mutex<HashMap<u64, oneshot::Sender<BistreResult<JsonRpcResponse>>>>;

struct ChildState {
    child: ContainedChild,
    containment: ChildContainment,
}

/// Kills the child process tree even if a graceful-shutdown wait task is aborted early.
struct KillOnDrop(Option<ChildContainment>);

impl Drop for KillOnDrop {
    fn drop(&mut self) {
        if let Some(containment) = self.0.take() {
            containment.kill_tree();
        }
    }
}

enum WriterCmd {
    Line(String),
    Close,
}

/// Shared state accessed by background reader/writer tasks without forming an `Arc` cycle.
struct SharedTransport {
    server_id: String,
    alive: AtomicBool,
    pending: PendingMap,
    quarantined_stdout: Mutex<Vec<String>>,
    child_state: Mutex<Option<ChildState>>,
}

impl SharedTransport {
    fn fail_all(&self, detail: &str, kill_now: bool) {
        self.alive.store(false, Ordering::SeqCst);
        let waiters: Vec<_> = lock_or_recover(&self.pending, "mcp_stdio_pending")
            .drain()
            .collect();
        for (_, tx) in waiters {
            drop(tx.send(Err(stdio_err(detail))));
        }
        if kill_now
            && let Some(state) = lock_or_recover(&self.child_state, "mcp_stdio_child").take()
        {
            state.containment.kill_tree();
        }
    }
}

/// Live stdio child process backed by dedicated reader/writer tasks and request-ID demuxing.
pub(crate) struct StdioTransport {
    shared: Arc<SharedTransport>,
    next_id: AtomicU64,
    last_activity_ms: AtomicI64,
    writer_tx: mpsc::Sender<WriterCmd>,
    close_writer: Arc<Notify>,
    reader_abort: Mutex<Option<tokio::task::AbortHandle>>,
    writer_abort: Mutex<Option<tokio::task::AbortHandle>>,
}

impl Drop for StdioTransport {
    fn drop(&mut self) {
        drop(self.shutdown(false));
    }
}

fn spawn_stderr_drain(mut stderr: ContainedStderr) {
    crate::task_spawn::spawn_erased(async move {
        let mut chunk = [0_u8; 4096];
        while let Ok(n) = stderr.read(&mut chunk).await {
            if n == 0 {
                break;
            }
        }
    });
}

impl StdioTransport {
    pub(crate) fn spawn(
        server: &McpServerConfig,
        resolved_env: &BTreeMap<String, String>,
    ) -> BistreResult<Arc<Self>> {
        let cmd_str = server.command.trim();
        if cmd_str.is_empty() {
            return Err(invalid_input("mcp_stdio_command_empty"));
        }
        crate::mcp_stdio::record_stdio_start(&server.id, Instant::now())?;
        let mut cmd = no_window_command(cmd_str);
        apply_user_env_overlay(&mut cmd, resolved_env);
        cmd.args(&server.args);
        let (mut child, containment) =
            spawn_contained_with_stdio(&mut cmd, ContainedStdioConfig::ALL_PIPED)
                .map_err(|_| stdio_err("mcp_stdio_spawn"))?;
        let stdin = child
            .stdin
            .take()
            .ok_or_else(|| internal_err("mcp_stdio_stdin"))?;
        let stdout = child
            .stdout
            .take()
            .ok_or_else(|| internal_err("mcp_stdio_stdout"))?;
        if let Some(stderr) = child.stderr.take() {
            spawn_stderr_drain(stderr);
        }
        let shared = Arc::new(SharedTransport {
            server_id: server.id.clone(),
            alive: AtomicBool::new(true),
            pending: Mutex::new(HashMap::new()),
            quarantined_stdout: Mutex::new(Vec::new()),
            child_state: Mutex::new(Some(ChildState { child, containment })),
        });
        let (writer_tx, writer_rx) = mpsc::channel(STDIO_WRITER_QUEUE);
        let close_writer = Arc::new(Notify::new());
        let writer_handle = crate::task_spawn::spawn_erased(run_writer_task(
            stdin,
            writer_rx,
            Arc::clone(&close_writer),
            Arc::clone(&shared),
        ))
        .abort_handle();
        let reader_handle = crate::task_spawn::spawn_erased(run_reader_task(
            BufReader::new(stdout),
            writer_tx.clone(),
            Arc::clone(&shared),
        ))
        .abort_handle();
        Ok(Arc::new(Self {
            shared,
            next_id: AtomicU64::new(1),
            last_activity_ms: AtomicI64::new(crate::engine_runs::utc_now_unix_ms()),
            writer_tx,
            close_writer,
            reader_abort: Mutex::new(Some(reader_handle)),
            writer_abort: Mutex::new(Some(writer_handle)),
        }))
    }

    pub(crate) fn is_alive(&self) -> bool {
        if !self.shared.alive.load(Ordering::SeqCst) {
            return false;
        }
        lock_or_recover(&self.shared.child_state, "mcp_stdio_child")
            .as_mut()
            .is_some_and(|s| matches!(s.child.try_wait(), Ok(None)))
    }

    pub(crate) fn take_quarantined(&self) -> Vec<String> {
        std::mem::take(&mut *lock_or_recover(
            &self.shared.quarantined_stdout,
            "mcp_stdio_quarantine",
        ))
    }

    /// Shuts down the child process. When `graceful` is true, closes stdin and returns a handle
    /// that waits up to [`STDIO_SHUTDOWN_GRACE`] before killing the tree (`true` = exited within
    /// grace, `false` = timed out and killed); `KillOnDrop` guarantees tree kill even if the
    /// returned task is aborted early (`D2-6`).
    pub(crate) fn shutdown(
        &self,
        graceful: bool,
    ) -> Option<crate::task_spawn::ErasedJoinHandle<bool>> {
        self.shared.fail_all("mcp_stdio_closed", false);
        self.close_writer.notify_one();
        if let Err(err) = self.writer_tx.try_send(WriterCmd::Close) {
            tracing::debug!(%err, "mcp stdio writer already closed");
        }
        if let Some(handle) = lock_or_recover(&self.reader_abort, "mcp_stdio_reader").take() {
            handle.abort();
        }
        if !graceful
            && let Some(handle) = lock_or_recover(&self.writer_abort, "mcp_stdio_writer").take()
        {
            handle.abort();
        }
        let state = lock_or_recover(&self.shared.child_state, "mcp_stdio_child").take()?;
        let guard = KillOnDrop(Some(state.containment));
        let runtime = match tokio::runtime::Handle::try_current() {
            Ok(rt) if graceful => rt,
            _ => return None,
        };
        let mut child = state.child;
        Some(crate::task_spawn::spawn_on_erased_value(
            &runtime,
            async move {
                let _guard = guard;
                let res = tokio::time::timeout(STDIO_SHUTDOWN_GRACE, child.wait()).await;
                if let Ok(Ok(_)) = res {
                    return true;
                }
                tracing::debug!(?res, "mcp stdio server did not exit cleanly; killing");
                false
            },
        ))
    }

    pub(crate) async fn send_line<T: Serialize + ?Sized>(&self, msg: &T) -> BistreResult<()> {
        let mut line = serde_json::to_string(msg).map_err(|_| stdio_err("mcp_json"))?;
        line.push('\n');
        self.send_raw_line(line).await
    }

    async fn send_raw_line(&self, line: String) -> BistreResult<()> {
        if !self.shared.alive.load(Ordering::SeqCst) {
            return Err(stdio_err("mcp_stdio_eof"));
        }
        match tokio::time::timeout(
            STDIO_WRITE_TIMEOUT,
            self.writer_tx.send(WriterCmd::Line(line)),
        )
        .await
        {
            Ok(Ok(())) => Ok(()),
            Ok(Err(_)) => Err(stdio_err("mcp_stdio_write")),
            Err(_) => {
                self.shared.fail_all("mcp_stdio_write_timeout", true);
                Err(stdio_err("mcp_stdio_write_timeout"))
            }
        }
    }

    pub(crate) fn next_request_id(&self) -> u64 {
        self.next_id.fetch_add(1, Ordering::Relaxed)
    }

    pub(crate) fn last_activity_ms(&self) -> i64 {
        self.last_activity_ms.load(Ordering::Relaxed)
    }

    #[cfg(test)]
    pub(crate) fn set_last_activity_ms(&self, ms: i64) {
        self.last_activity_ms.store(ms, Ordering::Relaxed);
    }

    pub(crate) async fn rpc<P: Serialize + ?Sized>(
        &self,
        method: &str,
        params: &P,
        timeout: Duration,
        cancel: &CancellationToken,
    ) -> BistreResult<JsonRpcResponse> {
        if cancel.is_cancelled() {
            return Err(stdio_err("mcp_cancelled"));
        }
        if !self.shared.alive.load(Ordering::SeqCst) {
            return Err(stdio_err("mcp_stdio_eof"));
        }
        let id = self.next_request_id();
        let mut line = serde_json::to_string(&JsonRpcRequest::new(id, method, params))
            .map_err(|_| stdio_err("mcp_json"))?;
        line.push('\n');
        self.rpc_encoded(id, line, timeout, cancel).await
    }

    async fn rpc_encoded(
        &self,
        id: u64,
        line: String,
        timeout: Duration,
        cancel: &CancellationToken,
    ) -> BistreResult<JsonRpcResponse> {
        let (tx, rx) = oneshot::channel();
        {
            let mut map = lock_or_recover(&self.shared.pending, "mcp_stdio_pending");
            if map.len() >= MAX_PENDING_STDIO_REQUESTS {
                return Err(stdio_err("mcp_stdio_too_many_inflight"));
            }
            map.insert(id, tx);
        }
        let mut cancel_guard = CancelOnDrop {
            shared: Arc::clone(&self.shared),
            writer_tx: self.writer_tx.clone(),
            request_id: id,
            armed: true,
        };
        let send_res = tokio::select! {
            biased;
            () = cancel.cancelled() => Err(stdio_err("mcp_cancelled")),
            res = self.send_raw_line(line) => res,
        };
        if let Err(err) = send_res {
            cancel_guard.armed = false;
            lock_or_recover(&self.shared.pending, "mcp_stdio_pending").remove(&id);
            return Err(err);
        }
        tokio::select! {
            biased;
            () = cancel.cancelled() => Err(stdio_err("mcp_cancelled")),
            res = tokio::time::timeout(timeout, rx) => match res {
                Ok(Ok(val)) => {
                    cancel_guard.armed = false;
                    self.last_activity_ms
                        .store(crate::engine_runs::utc_now_unix_ms(), Ordering::Relaxed);
                    val
                }
                Ok(Err(_)) => {
                    cancel_guard.armed = false;
                    Err(stdio_err("mcp_stdio_eof"))
                }
                Err(_) => Err(stdio_err("mcp_stdio_timeout")),
            }
        }
    }
}

async fn run_writer_task(
    mut stdin: ContainedStdin,
    mut rx: mpsc::Receiver<WriterCmd>,
    close_writer: Arc<Notify>,
    shared: Arc<SharedTransport>,
) {
    loop {
        let line = tokio::select! {
            biased;
            () = close_writer.notified() => break,
            cmd = rx.recv() => match cmd {
                Some(WriterCmd::Line(line)) => line,
                Some(WriterCmd::Close) | None => break,
            }
        };
        let write_res = tokio::time::timeout(STDIO_WRITE_TIMEOUT, async {
            stdin.write_all(line.as_bytes()).await?;
            stdin.flush().await
        })
        .await;
        let err_detail = match write_res {
            Ok(Ok(())) => continue,
            Ok(Err(_)) => "mcp_stdio_write",
            Err(_) => "mcp_stdio_write_timeout",
        };
        shared.fail_all(err_detail, true);
        break;
    }
    drop(stdin);
}

async fn run_reader_task(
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

#[derive(Default, Deserialize)]
#[serde(default, bound(deserialize = "'de: 'a"))]
struct StdioEnvelope<'a> {
    #[serde(borrow)]
    method: Option<&'a RawValue>,
    #[serde(borrow)]
    id: Option<&'a RawValue>,
}

async fn handle_stdout_line(
    trimmed: &str,
    writer_tx: &mpsc::Sender<WriterCmd>,
    shared: &SharedTransport,
) -> bool {
    if !trimmed.starts_with('{') {
        if serde_json::from_str::<IgnoredAny>(trimmed).is_err() {
            let mut q = lock_or_recover(&shared.quarantined_stdout, "mcp_stdio_quarantine");
            if q.len() < MAX_QUARANTINED_STDOUT_LINES {
                q.push(trimmed.to_owned());
            }
        }
        return true;
    }
    match serde_json::from_str::<StdioEnvelope<'_>>(trimmed) {
        Ok(env) if env.method.is_some() => {
            let method = env
                .method
                .and_then(|raw| crate::ok_opt(serde_json::from_str::<Cow<'_, str>>(raw.get())));
            if method.as_deref() == Some("notifications/tools/list_changed") {
                crate::mcp_refresh::note_list_changed(&shared.server_id);
            }
            if let (Some(req_id), Some(m)) = (env.id, method.as_deref()) {
                let raw_id = req_id.get();
                let line = if m == "ping" {
                    format!("{{\"jsonrpc\":\"2.0\",\"id\":{raw_id},\"result\":{{}}}}\n")
                } else {
                    format!(
                        "{{\"jsonrpc\":\"2.0\",\"id\":{raw_id},\"error\":{{\"code\":-32601,\"message\":\"Method not found\"}}}}\n"
                    )
                };
                return tokio::time::timeout(
                    STDIO_WRITE_TIMEOUT,
                    writer_tx.send(WriterCmd::Line(line)),
                )
                .await
                .is_ok_and(|res| res.is_ok());
            }
            true
        }
        Ok(env) => {
            if let Some(id) = env
                .id
                .and_then(|raw| crate::ok_opt(raw.get().trim().parse::<u64>()))
                && let Some(tx) = lock_or_recover(&shared.pending, "mcp_stdio_pending").remove(&id)
            {
                let outcome = match serde_json::from_str::<JsonRpcResponse>(trimmed) {
                    Ok(resp) => resp.into_result(),
                    Err(err) => {
                        tracing::warn!(%err, request_id = id, "mcp stdio response failed json decode");
                        Err(stdio_err("mcp_json"))
                    }
                };
                drop(tx.send(outcome));
            }
            true
        }
        Err(_) => {
            let mut q = lock_or_recover(&shared.quarantined_stdout, "mcp_stdio_quarantine");
            if q.len() < MAX_QUARANTINED_STDOUT_LINES {
                q.push(trimmed.to_owned());
            }
            true
        }
    }
}

async fn read_bounded_line<R: tokio::io::AsyncRead + Unpin>(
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
        if out.len().saturating_add(take) > MAX_STDIO_LINE_BYTES.saturating_add(1) {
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

/// Removes the dropped caller's waiter and notifies the server with `notifications/cancelled`
/// without blocking or corrupting the background `BufReader` (`D2-3`).
struct CancelOnDrop {
    shared: Arc<SharedTransport>,
    writer_tx: mpsc::Sender<WriterCmd>,
    request_id: u64,
    armed: bool,
}

#[derive(Serialize)]
struct CancelNotificationParams {
    #[serde(rename = "requestId")]
    request_id: u64,
    reason: &'static str,
}

impl Drop for CancelOnDrop {
    fn drop(&mut self) {
        if !self.armed {
            return;
        }
        lock_or_recover(&self.shared.pending, "mcp_stdio_pending").remove(&self.request_id);
        let notice = JsonRpcNotification::with_params(
            "notifications/cancelled",
            CancelNotificationParams {
                request_id: self.request_id,
                reason: "The caller stopped waiting.",
            },
        );
        let mut line = match serde_json::to_string(&notice) {
            Ok(encoded) => encoded,
            Err(err) => {
                tracing::debug!(%err, "mcp stdio cancel notice encode skipped");
                return;
            }
        };
        line.push('\n');
        if let Err(err) = self.writer_tx.try_send(WriterCmd::Line(line)) {
            tracing::debug!(%err, "mcp stdio cancel notice skipped");
        }
    }
}

#[cfg(test)]
#[path = "stdio_io_proptest.rs"]
mod stdio_io_proptest;
