//! Single-flight daemon relaunch coordination, crash-loop circuit breaker (`A-083`),
//! protocol-versioned handshake verification (`A-082`), and jittered event-stream reconnect (`A-080`).

use std::collections::VecDeque;
use std::future::Future;
use std::path::{Path, PathBuf};
use std::pin::Pin;
use std::sync::Arc;
use std::time::{Duration, Instant};

use bistre_protocol::{
    AppHealthSnapshot, BistreError, BistreResult, DaemonEventFrame, DaemonRpcRequest,
    DiagnosticKey, EngineEvent, IPC_PROTOCOL_VERSION,
};
use parking_lot::Mutex;
use tokio::sync::{broadcast, watch};

use crate::client::{
    DaemonStream, IPC_FRAME_TIMEOUT, open_daemon_stream, read_ipc_frame_when_ready,
    send_daemon_rpc_probe, write_ipc_frame,
};
use crate::locks::{DAEMON_START_WAIT, StartupLock};
use crate::{CORE_VERSION, DaemonRelauncher, SUBSCRIBE_EVENTS, emit_event};

/// Daemon restarts allowed within [`RELAUNCH_WINDOW`] before tripping the circuit breaker (`A-083`).
pub const MAX_RELAUNCHES: usize = 3;
/// Sliding window for the crash-loop relaunch circuit breaker (`A-083`: 3 restarts / 60s).
pub const RELAUNCH_WINDOW: Duration = Duration::from_secs(60);

/// Jittered reconnect schedule whose cumulative wait (`~12.4 s`) exceeds [`DAEMON_START_WAIT`] (`10 s`, `A-080`).
const RECONNECT_DELAYS_MS: [u64; 9] = [100, 250, 500, 1_050, 1_900, 2_050, 2_100, 2_200, 2_250];

/// Result of a versioned IPC handshake against a running daemon (`A-082`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DaemonHandshake {
    pub protocol_version: u32,
    pub core_version: String,
    pub health: AppHealthSnapshot,
}

/// Optional async failover hook invoked when the daemon cannot be reconnected.
/// Returns `true` when failover took over event forwarding cleanly.
pub type FailoverHook = Arc<dyn Fn() -> Pin<Box<dyn Future<Output = bool> + Send>> + Send + Sync>;

/// Probes the daemon's wire protocol version and core semver, failing fast on version drift (`A-082`).
pub async fn probe_handshake(endpoint: &str) -> BistreResult<DaemonHandshake> {
    let request = DaemonRpcRequest {
        protocol_version: IPC_PROTOCOL_VERSION,
        request_id: 0,
        method: "health".to_owned(),
        params: serde_json::Value::Null,
    };
    let response = send_daemon_rpc_probe(endpoint, request, IPC_FRAME_TIMEOUT).await?;
    if response.protocol_version != IPC_PROTOCOL_VERSION {
        return Err(BistreError::with_detail(
            DiagnosticKey::DaemonUnavailable,
            format!(
                "ipc_protocol_mismatch:client={IPC_PROTOCOL_VERSION};server={}",
                response.protocol_version
            ),
        ));
    }
    if let Some(err) = response.error {
        return Err(err);
    }
    let health: AppHealthSnapshot = serde_json::from_value(response.payload)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "rpc_decode"))?;
    let core_version = health.core_version.clone();
    Ok(DaemonHandshake {
        protocol_version: response.protocol_version,
        core_version,
        health,
    })
}

/// Single-flight coordinator serializing concurrent daemon relaunches and enforcing a shared
/// crash-loop budget across both unary RPCs and the event-stream follower (`D5-6`, `A-083`).
#[derive(Debug, Default)]
pub struct RelaunchCoordinator {
    spawn_lock: tokio::sync::Mutex<()>,
    history: Mutex<VecDeque<Instant>>,
}

impl RelaunchCoordinator {
    /// Ensures a compatible daemon is listening on `endpoint`, spawning at most once across
    /// concurrent callers and respecting the `MAX_RELAUNCHES / RELAUNCH_WINDOW` circuit breaker.
    pub async fn ensure_daemon_ready(
        &self,
        endpoint: &str,
        data_dir: Option<&Path>,
        relaunch: Option<&DaemonRelauncher>,
    ) -> BistreResult<bool> {
        let _single_flight = self.spawn_lock.lock().await;
        if handshake_matches(endpoint).await {
            return Ok(true);
        }
        let Some(relaunch) = relaunch else {
            return Ok(false);
        };
        if !self.try_consume_budget() {
            return Err(BistreError::with_detail(
                DiagnosticKey::DaemonUnavailable,
                "relaunch_circuit_open",
            ));
        }
        let startup_lock = if let Some(dir) = data_dir {
            Some(StartupLock::acquire_async(dir.to_path_buf()).await?)
        } else {
            None
        };
        if handshake_matches(endpoint).await {
            drop(startup_lock);
            return Ok(true);
        }
        if let Err(err) = relaunch() {
            drop(startup_lock);
            tracing::warn!(
                key = err.key.as_key(),
                "single-flight daemon relaunch failed"
            );
            return Err(err);
        }
        drop(startup_lock);
        Ok(poll_daemon_ready(endpoint, DAEMON_START_WAIT).await)
    }

    fn try_consume_budget(&self) -> bool {
        let now = Instant::now();
        let mut guard = self.history.lock();
        while guard
            .front()
            .is_some_and(|t| now.duration_since(*t) > RELAUNCH_WINDOW)
        {
            guard.pop_front();
        }
        if guard.len() >= MAX_RELAUNCHES {
            return false;
        }
        guard.push_back(now);
        true
    }
}

async fn handshake_matches(endpoint: &str) -> bool {
    probe_handshake(endpoint)
        .await
        .is_ok_and(|h| h.protocol_version == IPC_PROTOCOL_VERSION && h.core_version == CORE_VERSION)
}

async fn poll_daemon_ready(endpoint: &str, limit: Duration) -> bool {
    let deadline = tokio::time::Instant::now() + limit;
    let mut pause = Duration::from_millis(5);
    loop {
        if handshake_matches(endpoint).await {
            return true;
        }
        if tokio::time::Instant::now() + pause > deadline {
            return false;
        }
        tokio::time::sleep(pause).await;
        pause = (pause * 2).min(Duration::from_millis(50));
    }
}

/// Opens the versioned event stream. With `after`, the daemon replays what was logged after it.
pub async fn subscribe_events(endpoint: &str, after: Option<u64>) -> BistreResult<DaemonStream> {
    let mut stream = open_daemon_stream(endpoint).await?;
    let params = serde_json::to_value((after,))
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "rpc_encode"))?;
    let request = DaemonRpcRequest {
        protocol_version: IPC_PROTOCOL_VERSION,
        request_id: 0,
        method: SUBSCRIBE_EVENTS.to_owned(),
        params,
    };
    write_ipc_frame(&mut stream, &request).await?;
    Ok(stream)
}

/// Shared configuration for the long-lived daemon event follower task.
pub struct FollowConfig {
    pub endpoint: String,
    pub data_dir: Option<PathBuf>,
    pub tx: broadcast::Sender<EngineEvent>,
    pub relaunch: Option<DaemonRelauncher>,
    pub coordinator: Arc<RelaunchCoordinator>,
    pub on_failover: Option<FailoverHook>,
    pub shutdown_rx: watch::Receiver<bool>,
}

impl std::fmt::Debug for FollowConfig {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("FollowConfig")
            .field("endpoint", &self.endpoint)
            .finish_non_exhaustive()
    }
}

/// Forwards daemon events, reconnects with version re-verification (`A-082`) and jittered
/// backoff exceeding `DAEMON_START_WAIT` (`A-080`), exits promptly on shutdown (`A-084`),
/// and invokes `on_failover` if configured when permanently lost.
pub async fn follow_events(first: DaemonStream, cfg: FollowConfig) {
    let mut stream = first;
    let mut cursor: Option<u64> = None;
    let mut shutdown_rx = cfg.shutdown_rx.clone();
    loop {
        let ended = tokio::select! {
            err = forward_frames(&mut stream, &cfg.tx, &mut cursor) => err,
            () = wait_shutdown(&mut shutdown_rx) => return,
        };
        tracing::info!(
            key = ended.key.as_key(),
            detail = ended.detail_code.as_deref().unwrap_or(""),
            "daemon event stream ended"
        );
        if *shutdown_rx.borrow() {
            return;
        }
        let next = tokio::select! {
            res = reconnect(&cfg, cursor) => res,
            () = wait_shutdown(&mut shutdown_rx) => return,
        };
        if let Ok(Some(sub)) = next {
            stream = sub;
        } else {
            let circuit_open = next.as_ref().err().and_then(|e| e.detail_code.as_deref())
                == Some("relaunch_circuit_open");
            if let Some(hook) = &cfg.on_failover
                && hook().await
            {
                return;
            }
            let detail = if circuit_open {
                "relaunch_circuit_open"
            } else {
                "daemon_lost"
            };
            emit_event(
                &cfg.tx,
                EngineEvent::DiagnosticRaised {
                    key: DiagnosticKey::DaemonUnavailable,
                    detail_code: Some(detail.to_owned()),
                },
            );
            return;
        }
    }
}

async fn wait_shutdown(rx: &mut watch::Receiver<bool>) {
    if *rx.borrow() {
        return;
    }
    while rx.changed().await.is_ok() {
        if *rx.borrow() {
            return;
        }
    }
}

async fn forward_frames(
    stream: &mut DaemonStream,
    tx: &broadcast::Sender<EngineEvent>,
    cursor: &mut Option<u64>,
) -> BistreError {
    loop {
        match read_ipc_frame_when_ready::<_, DaemonEventFrame>(stream).await {
            Ok(frame) => {
                if frame.protocol_version != IPC_PROTOCOL_VERSION {
                    return BistreError::with_detail(
                        DiagnosticKey::DaemonUnavailable,
                        format!(
                            "ipc_protocol_mismatch:client={IPC_PROTOCOL_VERSION};server={}",
                            frame.protocol_version
                        ),
                    );
                }
                *cursor = Some(cursor.map_or(frame.cursor, |c| c.max(frame.cursor)));
                if let Some(event) = frame.event {
                    emit_event(tx, event);
                }
            }
            Err(err) => return err,
        }
    }
}

async fn reconnect(cfg: &FollowConfig, cursor: Option<u64>) -> BistreResult<Option<DaemonStream>> {
    for (attempt, delay_ms) in RECONNECT_DELAYS_MS.iter().enumerate() {
        tokio::time::sleep(Duration::from_millis(*delay_ms)).await;
        if handshake_matches(&cfg.endpoint).await
            && let Ok(sub) = subscribe_events(&cfg.endpoint, cursor).await
        {
            return Ok(Some(sub));
        }
        if attempt == 0 && cfg.relaunch.is_some() {
            match cfg
                .coordinator
                .ensure_daemon_ready(
                    &cfg.endpoint,
                    cfg.data_dir.as_deref(),
                    cfg.relaunch.as_ref(),
                )
                .await
            {
                Ok(true) => {
                    if let Ok(sub) = subscribe_events(&cfg.endpoint, cursor).await {
                        return Ok(Some(sub));
                    }
                }
                Ok(false) => {}
                Err(err) if err.detail_code.as_deref() == Some("relaunch_circuit_open") => {
                    return Err(err);
                }
                Err(err) => {
                    tracing::warn!(key = err.key.as_key(), "event reconnect relaunch failed");
                }
            }
        }
    }
    Ok(None)
}
