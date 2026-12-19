//! Single-flight daemon relaunch coordination, crash-loop circuit breaker (`A-083`),
//! protocol-versioned handshake verification (`A-082`), and jittered event-stream reconnect (`A-080`).

use std::collections::VecDeque;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use bistre_protocol::{
    AppHealthSnapshot, BistreError, BistreResult, DaemonEventFrame, DaemonRpcRequest,
    DiagnosticKey, EngineEvent, IPC_PROTOCOL_VERSION, lock_or_recover,
};
use tokio::sync::broadcast;

use crate::CORE_VERSION;
use crate::daemon_launch::{DAEMON_START_WAIT, StartupLock};
use crate::engine_rpc::{DaemonRelauncher, FailoverSlot, SUBSCRIBE_EVENTS, activate_failover};
use crate::ipc_client::{
    DaemonStream, IPC_FRAME_TIMEOUT, open_daemon_stream, read_ipc_frame_when_ready,
    send_daemon_rpc, write_ipc_frame,
};

/// Daemon restarts allowed within [`RELAUNCH_WINDOW`] before tripping the circuit breaker (`A-083`).
pub(crate) const MAX_RELAUNCHES: usize = 3;
/// Sliding window for the crash-loop relaunch circuit breaker (`A-083`: 3 restarts / 60s).
pub(crate) const RELAUNCH_WINDOW: Duration = Duration::from_secs(60);

/// Jittered reconnect schedule whose cumulative wait (`~12.4 s`) exceeds [`DAEMON_START_WAIT`] (`10 s`, `A-080`).
const RECONNECT_DELAYS_MS: [u64; 9] = [100, 250, 500, 1_050, 1_900, 2_050, 2_100, 2_200, 2_250];

/// Result of a versioned IPC handshake against a running daemon (`A-082`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct DaemonHandshake {
    pub(crate) protocol_version: u32,
    pub(crate) core_version: String,
}

/// Probes the daemon's wire protocol version and core semver, failing fast on version drift (`A-082`).
pub(crate) async fn probe_handshake(endpoint: &str) -> BistreResult<DaemonHandshake> {
    let request = DaemonRpcRequest {
        protocol_version: IPC_PROTOCOL_VERSION,
        request_id: 0,
        method: "health".to_owned(),
        params: serde_json::Value::Null,
    };
    let response = send_daemon_rpc(endpoint, request, IPC_FRAME_TIMEOUT).await?;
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
    Ok(DaemonHandshake {
        protocol_version: response.protocol_version,
        core_version: health.core_version,
    })
}

/// Single-flight coordinator serializing concurrent daemon relaunches and enforcing a shared
/// crash-loop budget across both unary RPCs and the event-stream follower (`D5-6`, `A-083`).
#[derive(Debug, Default)]
pub(crate) struct RelaunchCoordinator {
    spawn_lock: tokio::sync::Mutex<()>,
    history: Mutex<VecDeque<Instant>>,
}

impl RelaunchCoordinator {
    /// Ensures a compatible daemon is listening on `endpoint`, spawning at most once across
    /// concurrent callers and respecting the `MAX_RELAUNCHES / RELAUNCH_WINDOW` circuit breaker.
    pub(crate) async fn ensure_daemon_ready(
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
            let owned = dir.to_path_buf();
            Some(crate::off_worker::blocking(move || StartupLock::acquire(&owned)).await?)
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
        let mut guard = lock_or_recover(&self.history, "relaunch_history");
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
    let mut pause = Duration::from_millis(15);
    loop {
        if handshake_matches(endpoint).await {
            return true;
        }
        if tokio::time::Instant::now() + pause > deadline {
            return false;
        }
        tokio::time::sleep(pause).await;
        pause = (pause * 2).min(Duration::from_millis(250));
    }
}

/// Opens the versioned event stream. With `after`, the daemon replays what was logged after it.
pub(crate) async fn subscribe_events(
    endpoint: &str,
    after: Option<u64>,
) -> BistreResult<DaemonStream> {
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
pub(crate) struct FollowConfig {
    pub(crate) endpoint: String,
    pub(crate) data_dir: Option<PathBuf>,
    pub(crate) tx: broadcast::Sender<EngineEvent>,
    pub(crate) relaunch: Option<DaemonRelauncher>,
    pub(crate) coordinator: Arc<RelaunchCoordinator>,
    pub(crate) failover: FailoverSlot,
    pub(crate) failover_lock: Arc<tokio::sync::Mutex<()>>,
}

/// Forwards daemon events, reconnects with version re-verification (`A-082`) and jittered
/// backoff exceeding `DAEMON_START_WAIT` (`A-080`), and fails over in-process if permanently lost.
pub(crate) async fn follow_events(first: DaemonStream, cfg: FollowConfig) {
    let mut stream = first;
    let mut cursor: Option<u64> = None;
    loop {
        let ended = forward_frames(&mut stream, &cfg.tx, &mut cursor).await;
        tracing::info!(
            key = ended.key.as_key(),
            detail = ended.detail_code.as_deref().unwrap_or(""),
            "daemon event stream ended"
        );
        if cfg.failover.read().await.is_some() {
            return;
        }
        let next = reconnect(&cfg, cursor).await;
        if let Ok(Some(sub)) = next {
            stream = sub;
        } else {
            let circuit_open = next.as_ref().err().and_then(|e| e.detail_code.as_deref())
                == Some("relaunch_circuit_open");
            if let Some(dir) = cfg.data_dir.as_deref()
                && activate_failover(dir, &cfg.failover, &cfg.failover_lock, &cfg.tx)
                    .await
                    .is_some()
            {
                return;
            }
            let detail = if circuit_open {
                "relaunch_circuit_open"
            } else {
                "daemon_lost"
            };
            crate::events::emit(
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
                    crate::events::emit(tx, event);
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
