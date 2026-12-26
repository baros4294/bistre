//! Thin untyped desktop IPC client (`IpcRawClient`) backing IPC-only desktop `bistre-ffi`
//! without linking `bistre-core`, `rusqlite`, `reqwest`, `rustls`, `tiktoken`, or `regex`.

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant};

use base64::Engine as _;
use bistre_protocol::{
    AppHealthSnapshot, BistreError, BistreResult, DaemonRpcRequest, DiagnosticKey, EngineEvent,
    IPC_PROTOCOL_VERSION, RpcMutabilityKind, RpcWaitKind, SequencedEngineEvent,
    classify_rpc_method,
};
use parking_lot::Mutex;
use serde_json::Value;
use tokio::sync::{broadcast, watch};

use crate::DaemonRelauncher;
use crate::client::{
    IPC_REPLY_TIMEOUT, IPC_WORK_REPLY_TIMEOUT, canonical_data_dir, daemon_ipc_endpoint,
};
use crate::handshake::probe_compatible_daemon_health;
use crate::locks::{
    DAEMON_START_WAIT, StartupLock, detached_daemon_relauncher, probe_daemon_health,
    wait_until_daemon_ready, wait_until_writer_lock_free, writer_lock_is_free,
};
use crate::pool::{IpcMuxPool, MuxCallError};
use crate::relaunch::{
    FollowConfig, RelaunchCoordinator, SupervisorTimings, follow_events, subscribe_events,
};

const EVENT_BUFFER: usize = 1024;
const INITIAL_HEALTH_CACHE_TTL: Duration = Duration::from_secs(2);
/// Bounded grace period waiting for `daemon.lock` to clear before performing one spawn retry.
const DAEMON_LOCK_RETRY_WAIT: Duration = Duration::from_secs(2);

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
    /// under `StartupLock`, settling protocol/core version mismatches before connecting.
    pub async fn open_desktop(
        data_dir: &Path,
        daemon_exe: Option<PathBuf>,
    ) -> BistreResult<Arc<Self>> {
        let dir = canonical_data_dir(data_dir);
        let endpoint = daemon_ipc_endpoint(&dir);
        let (initial_health, relaunch) = ensure_desktop_daemon(&endpoint, &dir, daemon_exe).await?;
        let Some(health_snap) = initial_health else {
            return Err(BistreError::with_detail(
                DiagnosticKey::DaemonUnavailable,
                "daemon_not_running",
            ));
        };

        // Plain `events_tx` starts with 0 receivers so desktop FFI (which only consumes
        // `sequenced_tx`) never retains an unread 1024-slot ring buffer or clones every event.
        let events_tx = broadcast::Sender::new(16);
        let (sequenced_tx, initial_sequenced_rx) = broadcast::channel(EVENT_BUFFER);
        let (shutdown_tx, shutdown_rx) = watch::channel(false);
        let reconnect_wake = Arc::new(tokio::sync::Notify::new());
        let coordinator = Arc::new(RelaunchCoordinator::default());
        let pool = IpcMuxPool::new(endpoint.clone());
        let (stream_res, ()) = tokio::join!(
            subscribe_events(&endpoint, None),
            pool.prewarm(&coordinator)
        );
        let stream = stream_res?;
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
            initial_health: Mutex::new(Some((health_snap, Instant::now()))),
            shutdown_tx,
            reconnect_wake: Arc::clone(&reconnect_wake),
            follower: Mutex::new(None),
        });
        let follower = tokio::spawn(follow_events(
            stream,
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
        Ok(client)
    }

    /// Dispatches one JSON RPC call to `bistre-daemon` using pre-serialized JSON parameters
    /// and returning the raw JSON payload string without intermediate `serde_json::Value` trees.
    pub async fn call_raw_json(&self, method: &str, params_json: &str) -> BistreResult<String> {
        let (wait, mutability) = classify_rpc_method(method);
        let limit = wait_duration(wait);
        let request_id = self.next_request_id.fetch_add(1, Ordering::Relaxed);
        let response = match self
            .pool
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
        {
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
        response.into_payload_json()
    }

    /// Dispatches one JSON RPC call to `bistre-daemon`, enforcing `bistre-protocol` wait tiers
    /// and strict `D5-6` non-replay semantics for mutating methods.
    pub async fn call_raw(&self, method: &str, params: Value) -> BistreResult<Value> {
        let (wait, mutability) = classify_rpc_method(method);
        let limit = wait_duration(wait);
        let request_id = self.next_request_id.fetch_add(1, Ordering::Relaxed);
        let request = DaemonRpcRequest {
            protocol_version: IPC_PROTOCOL_VERSION,
            request_id,
            method: method.to_owned(),
            params,
        };
        let response = match self
            .pool
            .call(
                request,
                limit,
                &self.coordinator,
                Some(&self.data_dir),
                self.relaunch.as_ref(),
            )
            .await
        {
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
        Ok(response.payload)
    }

    /// Calls a daemon RPC returning base64-encoded bytes and decodes them into raw `Vec<u8>`.
    pub async fn call_base64_bytes(&self, method: &str, params: Value) -> BistreResult<Vec<u8>> {
        let params_json = serde_json::to_string(&params)
            .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "ipc_encode"))?;
        let raw = self.call_raw_json(method, &params_json).await?;
        let encoded: String = serde_json::from_str(&raw)
            .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "rpc_decode"))?;
        decode_base64(&encoded)
    }

    /// Calls a daemon RPC returning `Option<String>` base64 bytes and decodes them into `Option<Vec<u8>>`.
    pub async fn call_opt_base64_bytes(
        &self,
        method: &str,
        params: Value,
    ) -> BistreResult<Option<Vec<u8>>> {
        let params_json = serde_json::to_string(&params)
            .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "ipc_encode"))?;
        let raw = self.call_raw_json(method, &params_json).await?;
        let encoded: Option<String> = serde_json::from_str(&raw)
            .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "rpc_decode"))?;
        encoded.map(|s| decode_base64(&s)).transpose()
    }

    /// Sends a base64-encoded dictation WAV clip to `bistre-daemon` for transcription.
    pub async fn transcribe_dictation_audio(&self, wav_bytes: &[u8]) -> BistreResult<String> {
        let encoded = base64::engine::general_purpose::STANDARD.encode(wav_bytes);
        let params_json = serde_json::to_string(&[encoded])
            .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "ipc_encode"))?;
        let raw = self
            .call_raw_json("transcribe_dictation_audio", &params_json)
            .await?;
        serde_json::from_str(&raw)
            .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "rpc_decode"))
    }

    /// Forwards a Linux desktop helper action (`pick_folder`, `notify`, `open_*`, `speak_*`) to `bistre-daemon`.
    pub async fn linux_host_call(&self, action: String, args: Value) -> BistreResult<Value> {
        self.call_raw("_host_linux_call", serde_json::json!([action, args]))
            .await
    }

    /// Forwards a short RIFF/WAVE clip to `bistre-daemon` for Linux playback.
    pub async fn linux_play_wav_bytes(&self, wav_bytes: &[u8]) -> BistreResult<bool> {
        let encoded = base64::engine::general_purpose::STANDARD.encode(wav_bytes);
        let params_json = serde_json::to_string(&[encoded])
            .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "ipc_encode"))?;
        let raw = self
            .call_raw_json("_host_linux_play_wav", &params_json)
            .await?;
        serde_json::from_str(&raw)
            .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "rpc_decode"))
    }

    /// Requests copied files or PNG bytes from the Linux clipboard via `bistre-daemon`.
    pub async fn linux_clipboard_attachments(
        &self,
    ) -> BistreResult<(Vec<String>, Option<Vec<u8>>)> {
        let payload = self.call_raw("_host_linux_clipboard", Value::Null).await?;
        let files: Vec<String> = payload
            .get("files")
            .cloned()
            .map(serde_json::from_value)
            .transpose()
            .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "rpc_decode"))?
            .unwrap_or_default();
        let png = payload
            .get("png_base64")
            .and_then(Value::as_str)
            .map(decode_base64)
            .transpose()?;
        Ok((files, png))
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

fn decode_base64(raw: &str) -> BistreResult<Vec<u8>> {
    base64::engine::general_purpose::STANDARD
        .decode(raw)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InvalidInput, "rpc_base64"))
}

async fn ensure_desktop_daemon(
    endpoint: &str,
    dir: &Path,
    daemon_exe: Option<PathBuf>,
) -> BistreResult<(Option<AppHealthSnapshot>, Option<DaemonRelauncher>)> {
    if let Some(health) = probe_compatible_daemon_health(endpoint).await {
        let relaunch = daemon_exe.map(|exe| detached_daemon_relauncher(exe, dir.to_path_buf()));
        return Ok((Some(health), relaunch));
    }
    let startup_lock = StartupLock::acquire_async(dir.to_path_buf()).await?;
    let mut initial_health = probe_daemon_health(endpoint, dir).await?;
    let relaunch = if let Some(exe) = daemon_exe {
        if initial_health.is_none() {
            initial_health = spawn_daemon_with_retry(
                endpoint,
                dir,
                DAEMON_START_WAIT,
                DAEMON_LOCK_RETRY_WAIT,
                || bistre_crypto::containment::spawn_detached_daemon(&exe, dir),
            )
            .await;
        }
        Some(detached_daemon_relauncher(exe, dir.to_path_buf()))
    } else {
        None
    };
    drop(startup_lock);
    Ok((initial_health, relaunch))
}

#[cfg(unix)]
async fn unix_endpoint_is_blocked(endpoint: &str) -> bool {
    use std::os::unix::fs::FileTypeExt as _;
    let path = PathBuf::from(endpoint);
    match tokio::task::spawn_blocking(move || std::fs::symlink_metadata(&path)).await {
        Ok(Ok(meta)) => !meta.file_type().is_socket(),
        Ok(Err(err)) if err.kind() == std::io::ErrorKind::NotFound => false,
        Ok(Err(err)) => {
            tracing::debug!(error = %err, "Unix IPC endpoint pre-check stat failed");
            false
        }
        Err(err) => {
            tracing::debug!(error = %err, "Unix IPC endpoint pre-check task failed");
            false
        }
    }
}

pub(crate) async fn spawn_daemon_with_retry<F, E>(
    endpoint: &str,
    data_dir: &Path,
    start_wait: Duration,
    lock_retry_wait: Duration,
    mut spawn_fn: F,
) -> Option<AppHealthSnapshot>
where
    F: FnMut() -> Result<(), E>,
    E: std::fmt::Display,
{
    #[cfg(unix)]
    if unix_endpoint_is_blocked(endpoint).await {
        tracing::warn!(
            endpoint,
            "local IPC socket path is blocked by a non-socket entry; skipping daemon spawn"
        );
        return None;
    }
    if !writer_lock_is_free(data_dir).await
        && !wait_until_writer_lock_free(data_dir, lock_retry_wait).await
    {
        tracing::debug!("daemon.lock still held before initial spawn");
    }
    for attempt in 0..2_u8 {
        match spawn_fn() {
            Ok(()) => {
                if let Some(health) = wait_until_daemon_ready(endpoint, start_wait).await {
                    return Some(health);
                }
            }
            Err(err) => {
                tracing::warn!(error = %err, attempt, "daemon could not be started");
                return None;
            }
        }
        if attempt == 0 && wait_until_writer_lock_free(data_dir, lock_retry_wait).await {
            tracing::info!("daemon.lock cleared after contention race; retrying spawn once");
            continue;
        }
        break;
    }
    None
}
