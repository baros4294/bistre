//! Single-flight daemon relaunch coordination, crash-loop circuit breaker,
//! protocol-versioned handshake verification, and jittered event-stream reconnect.

use std::collections::VecDeque;
use std::future::Future;
use std::path::{Path, PathBuf};
use std::pin::Pin;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant};

use bistre_protocol::{
    BistreError, BistreResult, DaemonEventFrame, DaemonRpcRequest, DiagnosticKey, EngineEvent,
    EventStreamCursor, IPC_PROTOCOL_VERSION, SequencedEngineEvent,
};
use parking_lot::Mutex;
use tokio::sync::{broadcast, watch};

use crate::client::{DaemonStream, open_daemon_stream, write_ipc_frame};
use crate::handshake::handshake_matches;
pub use crate::handshake::{DaemonHandshake, probe_handshake};
use crate::locks::{DAEMON_START_WAIT, StartupLock, emit_sequenced_event, probe_daemon_health_opt};
use crate::pool::PersistentFrameReader;
use crate::{DaemonRelauncher, SUBSCRIBE_EVENTS, emit_event};

/// Daemon restarts allowed within [`RELAUNCH_WINDOW`] before tripping the circuit breaker.
pub const MAX_RELAUNCHES: usize = 3;
/// Sliding window for the crash-loop relaunch circuit breaker (3 restarts / 60s).
pub const RELAUNCH_WINDOW: Duration = Duration::from_mins(1);

/// Jittered reconnect schedule whose cumulative wait (`~12.4 s`) exceeds [`DAEMON_START_WAIT`] (`10 s`).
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

/// Optional async failover hook invoked when the daemon cannot be reconnected.
/// Returns `true` when failover took over event forwarding cleanly.
pub type FailoverHook = Arc<dyn Fn() -> Pin<Box<dyn Future<Output = bool> + Send>> + Send + Sync>;

/// Single-flight coordinator serializing concurrent daemon relaunches and enforcing a shared
/// crash-loop budget across both unary RPCs and the event-stream follower (`D5-6`).
#[derive(Debug, Default)]
pub struct RelaunchCoordinator {
    spawn_lock: tokio::sync::Mutex<()>,
    history: Mutex<VecDeque<Instant>>,
    daemon_generation: AtomicU64,
}

impl RelaunchCoordinator {
    /// Ensures a compatible daemon is listening on `endpoint`, settling older daemons under
    /// `StartupLock` before consuming relaunch budget or spawning.
    pub async fn ensure_daemon_ready(
        &self,
        endpoint: &str,
        data_dir: Option<&Path>,
        relaunch: Option<&DaemonRelauncher>,
    ) -> BistreResult<bool> {
        let observed_gen = self.daemon_generation();
        let _single_flight = self.spawn_lock.lock().await;
        if self.daemon_generation() != observed_gen {
            return Ok(true);
        }
        if handshake_matches(endpoint).await {
            self.record_daemon_reconnect();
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
        if probe_daemon_health_opt(endpoint, data_dir).await?.is_some() {
            drop(startup_lock);
            self.record_daemon_reconnect();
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
        if ready {
            self.record_daemon_reconnect();
        }
        Ok(ready)
    }

    /// Monotonic generation counter incremented whenever a daemon is started or reconnected.
    pub(crate) fn daemon_generation(&self) -> u64 {
        self.daemon_generation.load(Ordering::Acquire)
    }

    /// Records that a new or restarted daemon instance is now reachable.
    pub(crate) fn record_daemon_reconnect(&self) {
        self.daemon_generation.fetch_add(1, Ordering::AcqRel);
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
pub async fn subscribe_events(
    endpoint: &str,
    after: Option<EventStreamCursor>,
) -> BistreResult<DaemonStream> {
    let mut stream = open_daemon_stream(endpoint).await?;
    let request = DaemonRpcRequest {
        protocol_version: IPC_PROTOCOL_VERSION,
        request_id: 0,
        method: SUBSCRIBE_EVENTS.to_owned(),
        params: EventStreamCursor::encode_subscribe_params(after),
        binary_body: None,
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
/// and jittered backoff exceeding `DAEMON_START_WAIT`, exits promptly on
/// shutdown, invokes `on_failover` when configured, and otherwise emits
/// `DiagnosticKey::DaemonDisconnected` while continuing slow capped backoff probing until
/// reconnected (emitting `EngineEvent::EventStreamRestored` on every recovery).
pub async fn follow_events(first: DaemonStream, cfg: FollowConfig) {
    follow_events_loop(Some(first), None, cfg).await;
}

/// Connects `subscribe_events` asynchronously starting from `initial_cursor` (e.g. `event_cursor`
/// from `ipc_mux_boot`) and supervises the stream without blocking startup `chat_ready_ms`.
pub async fn follow_events_deferred(initial_cursor: Option<EventStreamCursor>, cfg: FollowConfig) {
    let mut shutdown_rx = cfg.shutdown_rx.clone();
    let first = tokio::select! {
        res = subscribe_events(&cfg.endpoint, initial_cursor) => match res {
            Ok(stream) => Some(stream),
            Err(err) => {
                tracing::debug!(
                    key = err.key.as_key(),
                    "deferred initial subscribe_events failed; entering reconnect loop"
                );
                None
            }
        },
        () = wait_shutdown(&mut shutdown_rx) => return,
    };
    follow_events_loop(first, initial_cursor, cfg).await;
}

async fn follow_events_loop(
    mut first: Option<DaemonStream>,
    mut cursor: Option<EventStreamCursor>,
    cfg: FollowConfig,
) {
    let mut shutdown_rx = cfg.shutdown_rx.clone();
    loop {
        if let Some(mut stream) = first.take() {
            let ended = tokio::select! {
                err = forward_frames(&mut stream, &cfg.tx, cfg.sequenced_tx.as_ref(), &mut cursor) => err,
                () = wait_shutdown(&mut shutdown_rx) => return,
            };
            // Release the dead pipe/socket handle before reconnecting or relaunching.
            drop(stream);
            tracing::info!(
                key = ended.key.as_key(),
                detail = ended.detail_code.as_deref().unwrap_or(""),
                "daemon event stream ended"
            );
        }
        if *shutdown_rx.borrow() {
            return;
        }
        match fast_reconnect(&cfg, cursor, &mut shutdown_rx).await {
            FastReconnectOutcome::Connected(sub) => {
                first = Some(sub);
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
                first = Some(sub);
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
    let has_plain = tx.receiver_count() > 0;
    if let Some(seq_tx) = sequenced_tx
        && seq_tx.receiver_count() > 0
    {
        if has_plain {
            let sequenced = SequencedEngineEvent {
                daemon_epoch,
                event_seq,
                event: event.clone(),
            };
            emit_sequenced_event(Some(seq_tx), sequenced);
            emit_event(tx, event);
        } else {
            let sequenced = SequencedEngineEvent {
                daemon_epoch,
                event_seq,
                event,
            };
            emit_sequenced_event(Some(seq_tx), sequenced);
        }
        return;
    }
    if has_plain {
        emit_event(tx, event);
    }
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
    cursor: &mut Option<EventStreamCursor>,
) -> BistreError {
    let mut frame_reader = PersistentFrameReader::default();
    loop {
        match frame_reader
            .read_next_when_ready::<_, DaemonEventFrame>(stream)
            .await
        {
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
                EventStreamCursor::observe_frame(cursor, frame.daemon_epoch, frame.cursor);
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
                } else {
                    frame_reader.shrink_idle();
                }
            }
            Err(err) => return err,
        }
    }
}

async fn try_subscribe_existing(
    endpoint: &str,
    cursor: Option<EventStreamCursor>,
) -> Option<DaemonStream> {
    if handshake_matches(endpoint).await
        && let Ok(sub) = subscribe_events(endpoint, cursor).await
    {
        return Some(sub);
    }
    None
}

async fn attempt_relaunch_subscribe(
    cfg: &FollowConfig,
    cursor: Option<EventStreamCursor>,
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
    cursor: Option<EventStreamCursor>,
    shutdown_rx: &mut watch::Receiver<bool>,
) -> FastReconnectOutcome {
    for (attempt, delay) in cfg.timings.fast_delays.iter().enumerate() {
        let woken = tokio::select! {
            () = wait_shutdown(shutdown_rx) => return FastReconnectOutcome::Shutdown,
            () = wait_wake(cfg.reconnect_wake.as_ref()) => true,
            () = tokio::time::sleep(*delay) => false,
        };
        if let Some(sub) = try_subscribe_existing(&cfg.endpoint, cursor).await {
            cfg.coordinator.record_daemon_reconnect();
            return FastReconnectOutcome::Connected(sub);
        }
        if (woken || attempt == 0) && cfg.relaunch.is_some() {
            match attempt_relaunch_subscribe(cfg, cursor).await {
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
    cursor: Option<EventStreamCursor>,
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
            cfg.coordinator.record_daemon_reconnect();
            return Some(sub);
        }
        if woken {
            delay = cfg.timings.slow_initial;
            if cfg.relaunch.is_some() {
                match attempt_relaunch_subscribe(cfg, cursor).await {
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
