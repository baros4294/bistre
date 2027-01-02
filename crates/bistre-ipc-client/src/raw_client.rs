//! Thin untyped desktop IPC client (`IpcRawClient`) backing IPC-only desktop `bistre-ffi`
//! without linking `bistre-core`, `rusqlite`, `reqwest`, `rustls`, `tiktoken`, or `regex`.

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant};

use bistre_protocol::{
    AppHealthSnapshot, BinaryRpcPayload, BistreError, BistreResult, DaemonRpcResponse,
    DiagnosticKey, EngineEvent, EventStreamCursor, RpcMutabilityKind, RpcWaitKind,
    SequencedEngineEvent, boot_snapshot_event_cursor, classify_rpc_method, decode_boot_snapshot_ui,
    decode_linux_clipboard, decode_opt_raw_bytes,
};
use parking_lot::Mutex;
use serde_json::value::RawValue;
use tokio::sync::{broadcast, watch};

use crate::DaemonRelauncher;
use crate::client::{
    IPC_REPLY_TIMEOUT, IPC_WORK_REPLY_TIMEOUT, canonical_data_dir, daemon_ipc_endpoint,
};
use crate::handshake::ensure_desktop_daemon_mux_boot;
#[cfg(all(test, unix))]
pub(crate) use crate::handshake::spawn_daemon_with_retry;
use crate::pool::{IpcMuxPool, MuxCallError};
use crate::relaunch::{
    FollowConfig, RelaunchCoordinator, SupervisorTimings, follow_events_deferred,
};

const EVENT_BUFFER: usize = 256;
const INITIAL_HEALTH_CACHE_TTL: Duration = Duration::from_secs(2);

/// Desktop IPC client that forwards raw JSON/binary RPCs to `bistre-daemon` over a persistent
/// multiplexed Named Pipe / Unix Domain Socket with single-flight relaunch and clean shutdown.
pub struct IpcRawClient {
    endpoint: String,
    data_dir: PathBuf,
    relaunch: Option<DaemonRelauncher>,
    coordinator: Arc<RelaunchCoordinator>,
    pool: IpcMuxPool,
    next_request_id: AtomicU64,
    events_tx: broadcast::Sender<EngineEvent>,
    sequenced_tx: broadcast::Sender<SequencedEngineEvent>,
    /// Pre-attached receiver created before `follow_events` spawns so early events are never
    /// dropped before the UI attaches.
    initial_sequenced_rx: Mutex<Option<broadcast::Receiver<SequencedEngineEvent>>>,
    /// Fresh health snapshot captured during the single startup handshake so `init_runtime`
    /// avoids a redundant mux `health` roundtrip.
    initial_health: Mutex<Option<(AppHealthSnapshot, Instant)>>,
    shutdown_tx: watch::Sender<bool>,
    reconnect_wake: Arc<tokio::sync::Notify>,
    follower: Mutex<Option<tokio::task::JoinHandle<()>>>,
}

impl std::fmt::Debug for IpcRawClient {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("IpcRawClient")
            .field("endpoint", &self.endpoint)
            .finish_non_exhaustive()
    }
}

impl IpcRawClient {
    /// Connects to an existing `bistre-daemon` for `data_dir` or launches `daemon_exe` detached
    /// under `StartupLock`, settling protocol/core version mismatches and returning the client
    /// alongside the raw `BootSnapshotBytes` from one fused `ipc_mux_boot` connection.
    ///
    /// Promotes the handshake stream directly into `IpcMuxPool` and starts `subscribe_events`
    /// asynchronously from `snap.event_cursor` so event subscription never blocks `chat_ready_ms`.
    pub async fn open_desktop_with_boot_snapshot(
        data_dir: &Path,
        daemon_exe: Option<PathBuf>,
        node_window_limit: usize,
    ) -> BistreResult<(Arc<Self>, Vec<u8>)> {
        let dir = canonical_data_dir(data_dir);
        let endpoint = daemon_ipc_endpoint(&dir);
        let (stream, boot_snapshot_bytes, relaunch) =
            ensure_desktop_daemon_mux_boot(&endpoint, &dir, daemon_exe, node_window_limit).await?;
        let boot_cursor =
            boot_snapshot_event_cursor(&boot_snapshot_bytes).map(|c| EventStreamCursor::new(0, c));

        // Plain `events_tx` starts with 0 receivers so desktop FFI (which only consumes
        // `sequenced_tx`) never retains an unread ring buffer or clones every event.
        let events_tx = broadcast::Sender::new(16);
        let (sequenced_tx, initial_sequenced_rx) = broadcast::channel(EVENT_BUFFER);
        let (shutdown_tx, shutdown_rx) = watch::channel(false);
        let reconnect_wake = Arc::new(tokio::sync::Notify::new());
        let coordinator = Arc::new(RelaunchCoordinator::default());
        let pool = IpcMuxPool::from_connected(endpoint.clone(), stream);
        let client = Arc::new(Self {
            endpoint: endpoint.clone(),
            data_dir: dir.clone(),
            relaunch: relaunch.clone(),
            coordinator: Arc::clone(&coordinator),
            pool,
            next_request_id: AtomicU64::new(1),
            events_tx: events_tx.clone(),
            sequenced_tx: sequenced_tx.clone(),
            initial_sequenced_rx: Mutex::new(Some(initial_sequenced_rx)),
            initial_health: Mutex::new(None),
            shutdown_tx,
            reconnect_wake: Arc::clone(&reconnect_wake),
            follower: Mutex::new(None),
        });
        let follower = crate::task_spawn::spawn_erased(follow_events_deferred(
            boot_cursor,
            FollowConfig {
                endpoint,
                data_dir: Some(dir),
                tx: events_tx,
                sequenced_tx: Some(sequenced_tx),
                relaunch,
                coordinator,
                on_failover: None,
                shutdown_rx,
                reconnect_wake: Some(reconnect_wake),
                timings: SupervisorTimings::default(),
            },
        ));
        *client.follower.lock() = Some(follower);
        Ok((client, boot_snapshot_bytes))
    }

    /// Connects to an existing `bistre-daemon` for `data_dir` or launches `daemon_exe` detached
    /// under `StartupLock`, using the single-connection `ipc_mux_boot` handshake and caching
    /// the decoded `AppHealthSnapshot` for `take_cached_health`.
    pub async fn open_desktop(
        data_dir: &Path,
        daemon_exe: Option<PathBuf>,
    ) -> BistreResult<Arc<Self>> {
        let (client, boot_bytes) =
            Self::open_desktop_with_boot_snapshot(data_dir, daemon_exe, 0).await?;
        if let Ok(decoded) = decode_boot_snapshot_ui(&boot_bytes) {
            *client.initial_health.lock() = Some((decoded.health, Instant::now()));
        }
        Ok(client)
    }

    /// Dispatches one RPC call to `bistre-daemon` using pre-serialized JSON parameters and
    /// returns the full [`DaemonRpcResponse`], preserving typed compact binary payloads.
    pub async fn call_raw_response(
        &self,
        method: &str,
        params_json: &str,
    ) -> BistreResult<DaemonRpcResponse> {
        self.call_raw_inner(method, params_json, None).await
    }

    /// Dispatches one RPC call carrying a raw binary body (`FrameKind::RpcRequestBin`) to
    /// `bistre-daemon` and returns the full [`DaemonRpcResponse`].
    pub async fn call_raw_bin_response(
        &self,
        method: &str,
        params_json: &str,
        binary_body: &[u8],
    ) -> BistreResult<DaemonRpcResponse> {
        self.call_raw_inner(method, params_json, Some(binary_body))
            .await
    }

    async fn call_raw_inner(
        &self,
        method: &str,
        params_json: &str,
        binary_body: Option<&[u8]>,
    ) -> BistreResult<DaemonRpcResponse> {
        let (wait, mutability) = classify_rpc_method(method);
        let limit = wait_duration(wait);
        let request_id = self.next_request_id.fetch_add(1, Ordering::Relaxed);
        let call_res = match binary_body {
            Some(body) => {
                self.pool
                    .call_raw_bin(
                        request_id,
                        method,
                        params_json,
                        body,
                        limit,
                        &self.coordinator,
                        Some(&self.data_dir),
                        self.relaunch.as_ref(),
                    )
                    .await
            }
            None => {
                self.pool
                    .call_raw_json(
                        request_id,
                        method,
                        params_json,
                        limit,
                        &self.coordinator,
                        Some(&self.data_dir),
                        self.relaunch.as_ref(),
                    )
                    .await
            }
        };
        let response = match call_res {
            Ok(resp) => resp,
            Err(MuxCallError::NotSent(err)) => return Err(err),
            Err(MuxCallError::Transport(err)) => {
                if mutability == RpcMutabilityKind::Mutating {
                    return Err(BistreError::with_detail(
                        DiagnosticKey::RunInterrupted,
                        "ipc_mutating_rpc_interrupted",
                    ));
                }
                return Err(err);
            }
        };
        if let Some(err) = response.error {
            return Err(err);
        }
        Ok(response)
    }

    /// Dispatches one JSON RPC call to `bistre-daemon` using pre-serialized JSON parameters
    /// and returning the raw JSON payload string without intermediate `serde_json::Value` trees.
    pub async fn call_raw_json(&self, method: &str, params_json: &str) -> BistreResult<String> {
        self.call_raw_response(method, params_json)
            .await?
            .into_payload_json()
    }

    /// Calls a daemon RPC returning [`BinaryRpcPayload::RawBytes`] without base64 or JSON encoding.
    pub async fn call_raw_bytes(&self, method: &str, params_json: &str) -> BistreResult<Vec<u8>> {
        let resp = self.call_raw_response(method, params_json).await?;
        match resp.binary_payload {
            Some(BinaryRpcPayload::RawBytes(bytes)) => Ok(bytes),
            _ => Err(BistreError::with_detail(
                DiagnosticKey::InternalError,
                "rpc_decode",
            )),
        }
    }

    /// Calls a daemon RPC returning [`BinaryRpcPayload::OptRawBytes`] without base64 or JSON encoding.
    pub async fn call_opt_raw_bytes(
        &self,
        method: &str,
        params_json: &str,
    ) -> BistreResult<Option<Vec<u8>>> {
        let resp = self.call_raw_response(method, params_json).await?;
        match resp.binary_payload {
            Some(BinaryRpcPayload::OptRawBytes(bytes)) => decode_opt_raw_bytes(&bytes),
            _ => Err(BistreError::with_detail(
                DiagnosticKey::InternalError,
                "rpc_decode",
            )),
        }
    }

    /// Sends raw dictation WAV bytes to `bistre-daemon` for transcription over binary IPC.
    pub async fn transcribe_dictation_audio(&self, wav_bytes: &[u8]) -> BistreResult<String> {
        let raw = self
            .call_raw_bin_response("transcribe_dictation_audio", "null", wav_bytes)
            .await?
            .into_payload_json()?;
        serde_json::from_str(&raw)
            .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "rpc_decode"))
    }

    /// Streams raw 16 kHz PCM16 mic bytes for a live voice session over binary IPC without base64.
    pub async fn send_live_voice_pcm_chunk(
        &self,
        session_id: &str,
        pcm_bytes: &[u8],
    ) -> BistreResult<()> {
        let params_json = serde_json::to_string(&(session_id,))
            .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "ipc_encode"))?;
        self.call_raw_bin_response("send_live_voice_pcm_chunk", &params_json, pcm_bytes)
            .await?;
        Ok(())
    }

    /// Forwards a Linux desktop helper action (`notify`, `open_*`, `speak_*`, `is_system_quiet`) to `bistre-daemon`.
    pub async fn linux_host_call(&self, action: &str, args_json: &str) -> BistreResult<String> {
        let raw_args: &RawValue = serde_json::from_str(args_json)
            .map_err(|_| BistreError::with_detail(DiagnosticKey::InvalidInput, "args"))?;
        let params_json = serde_json::to_string(&(action, raw_args))
            .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "ipc_encode"))?;
        self.call_raw_json("_host_linux_call", &params_json).await
    }

    /// Requests copied files or raw PNG bytes from the Linux clipboard via `bistre-daemon`.
    pub async fn linux_clipboard_attachments(
        &self,
    ) -> BistreResult<(Vec<String>, Option<Vec<u8>>)> {
        let resp = self
            .call_raw_response("_host_linux_clipboard", "null")
            .await?;
        match resp.binary_payload {
            Some(BinaryRpcPayload::LinuxClipboardBytes(bytes)) => decode_linux_clipboard(&bytes),
            _ => Err(BistreError::with_detail(
                DiagnosticKey::InternalError,
                "rpc_decode",
            )),
        }
    }

    /// Releases excess capacity retained by idle IPC pool structures and drops any expired
    /// startup health snapshot.
    pub fn shrink_idle_buffers(&self) {
        self.pool.shrink_idle();
        let mut health = self.initial_health.lock();
        if health
            .as_ref()
            .is_some_and(|(_, captured_at)| captured_at.elapsed() > INITIAL_HEALTH_CACHE_TTL)
        {
            *health = None;
        }
    }

    /// Consumes the initial health snapshot captured during `open_desktop` if still fresh,
    /// avoiding a redundant `health` RPC immediately after startup.
    pub fn take_cached_health(&self) -> Option<AppHealthSnapshot> {
        let (snap, captured_at) = self.initial_health.lock().take()?;
        (captured_at.elapsed() <= INITIAL_HEALTH_CACHE_TTL).then_some(snap)
    }

    /// Subscribes to live engine events forwarded from `bistre-daemon`.
    pub fn subscribe_events(&self) -> broadcast::Receiver<EngineEvent> {
        self.events_tx.subscribe()
    }

    /// Subscribes to sequenced engine events carrying daemon `(daemon_epoch, event_seq)` metadata,
    /// draining the pre-attached startup receiver on the first call.
    pub fn subscribe_sequenced_events(&self) -> broadcast::Receiver<SequencedEngineEvent> {
        self.initial_sequenced_rx
            .lock()
            .take()
            .unwrap_or_else(|| self.sequenced_tx.subscribe())
    }

    /// Resets the relaunch circuit-breaker budget and wakes the event-stream supervisor
    /// immediately without tearing down the IPC client or mux pool.
    pub fn reconnect_event_stream(&self) {
        self.coordinator.reset_budget();
        self.reconnect_wake.notify_one();
    }

    /// Detaches cleanly from `bistre-daemon`, closing the multiplexed pool and joining the follower task.
    pub async fn shutdown(&self) {
        if self.shutdown_tx.send(true).is_err() {
            tracing::debug!("IPC raw client shutdown receiver already closed");
        }
        self.pool.close_now();
        let handle = self.follower.lock().take();
        if let Some(mut task) = handle
            && tokio::time::timeout(Duration::from_secs(2), &mut task)
                .await
                .is_err()
        {
            task.abort();
        }
    }

    fn stop_sync(&self) {
        if self.shutdown_tx.send(true).is_err() {
            tracing::debug!("IPC raw client shutdown receiver already closed");
        }
        self.pool.close_now();
        if let Some(task) = self.follower.lock().take() {
            task.abort();
        }
    }
}

impl Drop for IpcRawClient {
    fn drop(&mut self) {
        self.stop_sync();
    }
}

const fn wait_duration(wait: RpcWaitKind) -> Duration {
    match wait {
        RpcWaitKind::Reply => IPC_REPLY_TIMEOUT,
        RpcWaitKind::Work => IPC_WORK_REPLY_TIMEOUT,
    }
}

#[cfg(test)]
mod tests {
    use std::path::{Path, PathBuf};

    fn collect_prod_rs_files(dir: &Path, out: &mut Vec<PathBuf>) -> std::io::Result<()> {
        for entry in std::fs::read_dir(dir)? {
            let entry = entry?;
            let path = entry.path();
            if entry.file_type()?.is_dir() {
                if path.file_name().is_some_and(|n| n == "tests") {
                    continue;
                }
                collect_prod_rs_files(&path, out)?;
            } else if path
                .extension()
                .is_some_and(|ext| ext.eq_ignore_ascii_case("rs"))
            {
                let is_test_file = path
                    .file_stem()
                    .and_then(|s| s.to_str())
                    .is_some_and(|s| s == "tests" || s.ends_with("_tests"));
                if !is_test_file {
                    out.push(path);
                }
            }
        }
        Ok(())
    }

    fn contains_forbidden_json_dom(line: &str) -> bool {
        let code = line.split("//").next().unwrap_or_default();
        code.contains("serde_json::Value")
            || code.contains("serde_json::json!")
            || code.contains("json!(")
    }

    #[test]
    fn prod_ipc_ffi_storage_daemon_have_zero_serde_json_value_dom()
    -> Result<(), Box<dyn std::error::Error>> {
        let workspace_root = Path::new(env!("CARGO_MANIFEST_DIR"))
            .parent()
            .and_then(Path::parent)
            .ok_or("missing workspace root")?;
        let target_dirs = [
            "crates/bistre-ipc-client/src",
            "crates/bistre-ffi/src",
            "crates/bistre-storage/src",
            "crates/bistre-daemon/src",
        ];
        let mut violations = Vec::new();
        for rel in target_dirs {
            let mut files = Vec::new();
            collect_prod_rs_files(&workspace_root.join(rel), &mut files)?;
            for file in files {
                let source = bistre_protocol::read_bounded_to_string(&file, 16 * 1024 * 1024)?;
                let lines: Vec<&str> = source.lines().collect();
                for (idx, line) in lines.iter().enumerate() {
                    let trimmed = line.trim();
                    if trimmed == "#[cfg(test)]"
                        && lines.get(idx + 1).is_some_and(|next| {
                            next.trim_start().starts_with("mod ") && next.contains('{')
                        })
                    {
                        break;
                    }
                    if contains_forbidden_json_dom(trimmed) {
                        violations.push(format!("{}:{}: {trimmed}", file.display(), idx + 1));
                    }
                }
            }
        }
        assert!(
            violations.is_empty(),
            "found forbidden serde_json::Value or json! DOM usage in production files:\n{}",
            violations.join("\n")
        );
        Ok(())
    }
}
