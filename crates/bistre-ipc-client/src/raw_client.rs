//! Thin untyped desktop IPC client (`IpcRawClient`) backing IPC-only desktop `bistre-ffi`
//! without linking `bistre-core`, `rusqlite`, `reqwest`, `rustls`, `tiktoken`, or `regex`.

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

use base64::Engine as _;
use bistre_protocol::{
    BistreError, BistreResult, DaemonRpcRequest, DiagnosticKey, EngineEvent, IPC_PROTOCOL_VERSION,
    RpcMutabilityKind, RpcWaitKind, classify_rpc_method, ensure_private_dir,
};
use parking_lot::Mutex;
use serde_json::Value;
use tokio::sync::{broadcast, watch};

use crate::DaemonRelauncher;
use crate::client::{
    IPC_REPLY_TIMEOUT, IPC_WORK_REPLY_TIMEOUT, canonical_data_dir, daemon_ipc_endpoint,
    probe_daemon_alive,
};
use crate::locks::{
    DAEMON_START_WAIT, StartupLock, detached_daemon_relauncher, settle_daemon_version, wait_until,
};
use crate::pool::{IpcMuxPool, MuxCallError};
use crate::relaunch::{FollowConfig, RelaunchCoordinator, follow_events, subscribe_events};

const EVENT_BUFFER: usize = 1024;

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
    shutdown_tx: watch::Sender<bool>,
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
    /// under `StartupLock`, settling protocol/core version mismatches before connecting (`A-082`, `A-083`).
    pub async fn open_desktop(
        data_dir: &Path,
        daemon_exe: Option<PathBuf>,
    ) -> BistreResult<Arc<Self>> {
        let dir = canonical_data_dir(data_dir);
        let dir_for_create = dir.clone();
        tokio::task::spawn_blocking(move || ensure_private_dir(&dir_for_create))
            .await
            .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "data_dir_join"))?
            .map_err(|_| {
                BistreError::with_detail(DiagnosticKey::InternalError, "data_dir_create")
            })?;
        let endpoint = daemon_ipc_endpoint(&dir);
        let startup_lock = StartupLock::acquire_async(dir.clone()).await?;

        let mut alive = probe_daemon_alive(&endpoint).await;
        if alive {
            alive = settle_daemon_version(&endpoint).await?;
        }
        let relaunch = if let Some(exe) = daemon_exe {
            if !alive {
                match bistre_crypto::containment::spawn_detached_daemon(&exe, &dir) {
                    Ok(()) => {
                        alive =
                            wait_until(DAEMON_START_WAIT, || probe_daemon_alive(&endpoint), true)
                                .await;
                    }
                    Err(err) => {
                        tracing::warn!(error = %err, "daemon could not be started");
                    }
                }
            }
            Some(detached_daemon_relauncher(exe, dir.clone()))
        } else {
            None
        };
        drop(startup_lock);

        if !alive {
            return Err(BistreError::with_detail(
                DiagnosticKey::DaemonUnavailable,
                "daemon_not_running",
            ));
        }

        let (events_tx, _) = broadcast::channel(EVENT_BUFFER);
        let (shutdown_tx, shutdown_rx) = watch::channel(false);
        let stream = subscribe_events(&endpoint, None).await?;
        let coordinator = Arc::new(RelaunchCoordinator::default());
        let client = Arc::new(Self {
            endpoint: endpoint.clone(),
            data_dir: dir.clone(),
            relaunch: relaunch.clone(),
            coordinator: Arc::clone(&coordinator),
            pool: IpcMuxPool::new(endpoint.clone()),
            next_request_id: AtomicU64::new(1),
            events_tx: events_tx.clone(),
            shutdown_tx,
            follower: Mutex::new(None),
        });
        let follower = tokio::spawn(follow_events(
            stream,
            FollowConfig {
                endpoint,
                data_dir: Some(dir),
                tx: events_tx,
                relaunch,
                coordinator,
                on_failover: None,
                shutdown_rx,
            },
        ));
        *client.follower.lock() = Some(follower);
        Ok(client)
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
        let payload = self.call_raw(method, params).await?;
        let encoded: String = serde_json::from_value(payload)
            .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "rpc_decode"))?;
        decode_base64(&encoded)
    }

    /// Calls a daemon RPC returning `Option<String>` base64 bytes and decodes them into `Option<Vec<u8>>`.
    pub async fn call_opt_base64_bytes(
        &self,
        method: &str,
        params: Value,
    ) -> BistreResult<Option<Vec<u8>>> {
        let payload = self.call_raw(method, params).await?;
        let encoded: Option<String> = serde_json::from_value(payload)
            .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "rpc_decode"))?;
        encoded.map(|raw| decode_base64(&raw)).transpose()
    }

    /// Forwards a Linux desktop helper action (`pick_folder`, `notify`, `open_*`, `speak_*`) to `bistre-daemon`.
    pub async fn linux_host_call(&self, action: String, args: Value) -> BistreResult<Value> {
        self.call_raw("_host_linux_call", serde_json::json!([action, args]))
            .await
    }

    /// Forwards a short RIFF/WAVE clip to `bistre-daemon` for Linux playback.
    pub async fn linux_play_wav_bytes(&self, wav_bytes: &[u8]) -> BistreResult<bool> {
        let encoded = base64::engine::general_purpose::STANDARD.encode(wav_bytes);
        let payload = self
            .call_raw("_host_linux_play_wav", serde_json::json!([encoded]))
            .await?;
        serde_json::from_value(payload)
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

    /// Subscribes to live engine events forwarded from `bistre-daemon`.
    pub fn subscribe_events(&self) -> broadcast::Receiver<EngineEvent> {
        self.events_tx.subscribe()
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
