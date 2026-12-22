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
    DiagnosticKey, EngineEvent, IPC_PROTOCOL_VERSION, SequencedEngineEvent,
};
use parking_lot::Mutex;
use tokio::sync::{broadcast, watch};

use crate::client::{
    DaemonStream, IPC_FRAME_TIMEOUT, open_daemon_stream, read_ipc_frame_when_ready,
    send_daemon_rpc_probe, write_ipc_frame,
};
use crate::locks::{DAEMON_START_WAIT, StartupLock, emit_sequenced_event};
use crate::{CORE_VERSION, DaemonRelauncher, SUBSCRIBE_EVENTS, emit_event};

/// Daemon restarts allowed within [`RELAUNCH_WINDOW`] before tripping the circuit breaker (`A-083`).
pub const MAX_RELAUNCHES: usize = 3;
/// Sliding window for the crash-loop relaunch circuit breaker (`A-083`: 3 restarts / 60s).
pub const RELAUNCH_WINDOW: Duration = Duration::from_secs(60);

/// Jittered reconnect schedule whose cumulative wait (`~12.4 s`) exceeds [`DAEMON_START_WAIT`] (`10 s`, `A-080`).
const RECONNECT_DELAYS_MS: [u64; 9] = [100, 250, 500, 1_050, 1_900, 2_050, 2_100, 2_200, 2_250];
/// Initial interval for supervised slow backoff probing after fast reconnect exhausts.
pub const SLOW_PROBE_INITIAL_DELAY: Duration = Duration::from_secs(2);
/// Maximum capped interval for supervised slow backoff probing.
pub const SLOW_PROBE_MAX_DELAY: Duration = Duration::from_secs(30);

/// Backoff schedule for the supervised event-stream follower.
#[derive(Debug, Clone)]
pub struct SupervisorTimings {
    pub fast_delays: Vec<Duration>,
    pub slow_initial: Duration,
    pub slow_max: Duration,
}

impl Default for SupervisorTimings {
    fn default() -> Self {
        Self {
            fast_delays: RECONNECT_DELAYS_MS
                .into_iter()
                .map(Duration::from_millis)
                .collect(),
            slow_initial: SLOW_PROBE_INITIAL_DELAY,
            slow_max: SLOW_PROBE_MAX_DELAY,
        }
    }
}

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
        let startup_lock = if let Some(dir) = data_dir {
            Some(StartupLock::acquire_async(dir.to_path_buf()).await?)
        } else {
            None
        };
        if handshake_matches(endpoint).await {
            drop(startup_lock);
            return Ok(true);
        }
        if !self.try_consume_budget() {
            drop(startup_lock);
            return Err(BistreError::with_detail(
                DiagnosticKey::DaemonUnavailable,
                "relaunch_circuit_open",
            ));
        }
        if let Err(err) = relaunch() {
            drop(startup_lock);
            tracing::warn!(
                key = err.key.as_key(),
                "single-flight daemon relaunch failed"
            );
            return Err(err);
        }
        let ready = poll_daemon_ready(endpoint, DAEMON_START_WAIT).await;
        drop(startup_lock);
        Ok(ready)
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

    /// Clears the sliding crash-loop budget window on explicit user reconnect.
    pub fn reset_budget(&self) {
        self.history.lock().clear();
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
    pub sequenced_tx: Option<broadcast::Sender<SequencedEngineEvent>>,
    pub relaunch: Option<DaemonRelauncher>,
    pub coordinator: Arc<RelaunchCoordinator>,
    pub on_failover: Option<FailoverHook>,
    pub shutdown_rx: watch::Receiver<bool>,
    /// Optional wake signal to interrupt backoff and retry immediately on user reconnect.
    pub reconnect_wake: Option<Arc<tokio::sync::Notify>>,
    pub timings: SupervisorTimings,
}

impl std::fmt::Debug for FollowConfig {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("FollowConfig")
            .field("endpoint", &self.endpoint)
            .finish_non_exhaustive()
    }
}

enum FastReconnectOutcome {
    Connected(DaemonStream),
    Shutdown,
    Exhausted { circuit_open: bool },
}

/// Supervises the daemon event stream: forwards frames, reconnects with version re-verification
/// (`A-082`) and jittered backoff exceeding `DAEMON_START_WAIT` (`A-080`), exits promptly on
/// shutdown (`A-084`), invokes `on_failover` when configured, and otherwise emits
/// `DiagnosticKey::DaemonDisconnected` while continuing slow capped backoff probing until
/// reconnected (emitting `EngineEvent::EventStreamRestored` on every recovery).
pub async fn follow_events(first: DaemonStream, cfg: FollowConfig) {
    let mut stream = first;
    let mut cursor: Option<u64> = None;
    let mut shutdown_rx = cfg.shutdown_rx.clone();
    loop {
        let ended = tokio::select! {
            err = forward_frames(&mut stream, &cfg.tx, cfg.sequenced_tx.as_ref(), &mut cursor) => err,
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
        match fast_reconnect(&cfg, cursor, &mut shutdown_rx).await {
            FastReconnectOutcome::Connected(sub) => {
                stream = sub;
                emit_both(
                    &cfg.tx,
                    cfg.sequenced_tx.as_ref(),
                    None,
                    None,
                    EngineEvent::EventStreamRestored,
                );
            }
            FastReconnectOutcome::Shutdown => return,
            FastReconnectOutcome::Exhausted { circuit_open } => {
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
                emit_disconnected(&cfg.tx, cfg.sequenced_tx.as_ref(), detail);
                let Some(sub) = slow_probe_until_reconnected(&cfg, cursor, &mut shutdown_rx).await
                else {
                    return;
                };
                stream = sub;
                emit_both(
                    &cfg.tx,
                    cfg.sequenced_tx.as_ref(),
                    None,
                    None,
                    EngineEvent::EventStreamRestored,
                );
            }
        }
    }
}

fn emit_both(
    tx: &broadcast::Sender<EngineEvent>,
    sequenced_tx: Option<&broadcast::Sender<SequencedEngineEvent>>,
    daemon_epoch: Option<u64>,
    event_seq: Option<u64>,
    event: EngineEvent,
) {
    if let Some(seq_tx) = sequenced_tx {
        let sequenced = SequencedEngineEvent {
            daemon_epoch,
            event_seq,
            event: event.clone(),
        };
        emit_sequenced_event(Some(seq_tx), sequenced);
    }
    emit_event(tx, event);
}

fn emit_disconnected(
    tx: &broadcast::Sender<EngineEvent>,
    sequenced_tx: Option<&broadcast::Sender<SequencedEngineEvent>>,
    detail: &str,
) {
    emit_both(
        tx,
        sequenced_tx,
        None,
        None,
        EngineEvent::DiagnosticRaised {
            key: DiagnosticKey::DaemonDisconnected,
            detail_code: Some(detail.to_owned()),
        },
    );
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

async fn wait_wake(wake: Option<&Arc<tokio::sync::Notify>>) {
    match wake {
        Some(notify) => notify.notified().await,
        None => std::future::pending::<()>().await,
    }
}

async fn forward_frames(
    stream: &mut DaemonStream,
    tx: &broadcast::Sender<EngineEvent>,
    sequenced_tx: Option<&broadcast::Sender<SequencedEngineEvent>>,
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
                    if matches!(event, EngineEvent::Unknown) {
                        tracing::debug!(
                            cursor = frame.cursor,
                            daemon_epoch = frame.daemon_epoch,
                            "ignoring forward-version unknown engine event on IPC stream"
                        );
                        continue;
                    }
                    let daemon_epoch = (frame.daemon_epoch > 0).then_some(frame.daemon_epoch);
                    let event_seq =
                        (!event.is_streamed_only() && frame.cursor > 0).then_some(frame.cursor);
                    emit_both(tx, sequenced_tx, daemon_epoch, event_seq, event);
                }
            }
            Err(err) => return err,
        }
    }
}

async fn try_subscribe_existing(endpoint: &str, cursor: Option<u64>) -> Option<DaemonStream> {
    if handshake_matches(endpoint).await
        && let Ok(sub) = subscribe_events(endpoint, cursor).await
    {
        return Some(sub);
    }
    None
}

async fn attempt_relaunch_and_subscribe(
    cfg: &FollowConfig,
    cursor: Option<u64>,
) -> BistreResult<Option<DaemonStream>> {
    match cfg
        .coordinator
        .ensure_daemon_ready(
            &cfg.endpoint,
            cfg.data_dir.as_deref(),
            cfg.relaunch.as_ref(),
        )
        .await
    {
        Ok(true) => match subscribe_events(&cfg.endpoint, cursor).await {
            Ok(sub) => Ok(Some(sub)),
            Err(err) => {
                tracing::warn!(
                    key = err.key.as_key(),
                    "event reconnect subscribe failed after relaunch"
                );
                Ok(None)
            }
        },
        Ok(false) => Ok(None),
        Err(err) if err.detail_code.as_deref() == Some("relaunch_circuit_open") => Err(err),
        Err(err) => {
            tracing::warn!(key = err.key.as_key(), "event reconnect relaunch failed");
            Ok(None)
        }
    }
}

async fn fast_reconnect(
    cfg: &FollowConfig,
    cursor: Option<u64>,
    shutdown_rx: &mut watch::Receiver<bool>,
) -> FastReconnectOutcome {
    for (attempt, delay) in cfg.timings.fast_delays.iter().enumerate() {
        let woken = tokio::select! {
            () = wait_shutdown(shutdown_rx) => return FastReconnectOutcome::Shutdown,
            () = wait_wake(cfg.reconnect_wake.as_ref()) => true,
            () = tokio::time::sleep(*delay) => false,
        };
        if let Some(sub) = try_subscribe_existing(&cfg.endpoint, cursor).await {
            return FastReconnectOutcome::Connected(sub);
        }
        if (woken || attempt == 0) && cfg.relaunch.is_some() {
            match attempt_relaunch_and_subscribe(cfg, cursor).await {
                Ok(Some(sub)) => return FastReconnectOutcome::Connected(sub),
                Ok(None) => {}
                Err(_) => return FastReconnectOutcome::Exhausted { circuit_open: true },
            }
        }
    }
    FastReconnectOutcome::Exhausted {
        circuit_open: false,
    }
}

async fn slow_probe_until_reconnected(
    cfg: &FollowConfig,
    cursor: Option<u64>,
    shutdown_rx: &mut watch::Receiver<bool>,
) -> Option<DaemonStream> {
    let mut delay = cfg.timings.slow_initial;
    loop {
        let woken = tokio::select! {
            () = wait_shutdown(shutdown_rx) => return None,
            () = wait_wake(cfg.reconnect_wake.as_ref()) => true,
            () = tokio::time::sleep(delay) => false,
        };
        if let Some(sub) = try_subscribe_existing(&cfg.endpoint, cursor).await {
            return Some(sub);
        }
        if woken {
            delay = cfg.timings.slow_initial;
            if cfg.relaunch.is_some() {
                match attempt_relaunch_and_subscribe(cfg, cursor).await {
                    Ok(Some(sub)) => return Some(sub),
                    Ok(None) => {
                        emit_disconnected(&cfg.tx, cfg.sequenced_tx.as_ref(), "daemon_lost");
                    }
                    Err(_) => emit_disconnected(
                        &cfg.tx,
                        cfg.sequenced_tx.as_ref(),
                        "relaunch_circuit_open",
                    ),
                }
            } else {
                emit_disconnected(&cfg.tx, cfg.sequenced_tx.as_ref(), "daemon_lost");
            }
        } else {
            delay = delay.saturating_mul(2).min(cfg.timings.slow_max);
        }
    }
}

#[cfg(test)]
mod relaunch_tests;
