//! Long-lived daemon event-stream subscription, frame forwarding, and supervised reconnect.

use std::future::Future;
use std::path::PathBuf;
use std::pin::Pin;
use std::sync::Arc;
use std::time::Duration;

use bistre_protocol::{
    BistreError, BistreResult, DaemonEventFrame, DaemonRpcRequest, DiagnosticKey, EngineEvent,
    EventStreamCursor, IPC_PROTOCOL_VERSION, SequencedEngineEvent,
};
use tokio::sync::{broadcast, watch};

use super::RelaunchCoordinator;
use crate::client::{DaemonStream, IPC_FRAME_TIMEOUT, open_daemon_stream, write_ipc_frame};
use crate::handshake::{handshake_matches, is_handshake_auth_error};
use crate::locks::{DAEMON_DOWNGRADE_BLOCKED, DAEMON_VERSION_UNPARSEABLE, emit_sequenced_event};
use crate::pool::PersistentFrameReader;
use crate::{DaemonRelauncher, SUBSCRIBE_EVENTS, emit_event};

/// Jittered reconnect schedule whose cumulative wait (`~12.4 s`) exceeds `DAEMON_START_WAIT` (`10 s`).
const RECONNECT_DELAYS_MS: [u64; 9] = [100, 250, 500, 1_050, 1_900, 2_050, 2_100, 2_200, 2_250];
/// Initial interval for supervised slow backoff probing after fast reconnect exhausts.
pub const SLOW_PROBE_INITIAL_DELAY: Duration = Duration::from_secs(2);
/// Maximum capped interval for supervised slow backoff probing.
pub const SLOW_PROBE_MAX_DELAY: Duration = Duration::from_secs(30);
/// Floor for slow probe backoff so misconfigured zero timings never spin-loop.
const MIN_SLOW_PROBE_DELAY: Duration = Duration::from_millis(1);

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

impl SupervisorTimings {
    pub(super) fn clamped_slow_bounds(&self) -> (Duration, Duration) {
        let initial = self.slow_initial.max(MIN_SLOW_PROBE_DELAY);
        let max = self.slow_max.max(initial);
        (initial, max)
    }
}

/// Optional async failover hook invoked when the daemon cannot be reconnected.
/// Returns `true` when failover took over event forwarding cleanly.
pub type FailoverHook = Arc<dyn Fn() -> Pin<Box<dyn Future<Output = bool> + Send>> + Send + Sync>;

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
    tokio::time::timeout(IPC_FRAME_TIMEOUT, write_ipc_frame(&mut stream, &request))
        .await
        .map_err(|_| BistreError::with_detail(DiagnosticKey::DaemonUnavailable, "ipc_timeout"))??;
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
    Exhausted { detail: String },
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
            FastReconnectOutcome::Exhausted { detail } => {
                if let Some(hook) = &cfg.on_failover
                    && hook().await
                {
                    return;
                }
                emit_disconnected(&cfg.tx, cfg.sequenced_tx.as_ref(), &detail);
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

pub(super) fn emit_both(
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
        let frame = match frame_reader
            .read_next_when_ready::<_, DaemonEventFrame>(stream)
            .await
        {
            Ok(frame) => frame,
            Err(err) => return err,
        };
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
        let Some(event) = frame.event else {
            frame_reader.shrink_idle();
            continue;
        };
        if matches!(event, EngineEvent::Unknown) {
            tracing::debug!(
                cursor = frame.cursor,
                daemon_epoch = frame.daemon_epoch,
                "ignoring forward-version unknown engine event on IPC stream"
            );
            continue;
        }
        let daemon_epoch = (frame.daemon_epoch > 0).then_some(frame.daemon_epoch);
        let event_seq = (!event.is_streamed_only() && frame.cursor > 0).then_some(frame.cursor);
        emit_both(tx, sequenced_tx, daemon_epoch, event_seq, event);
        frame_reader.shrink_idle();
    }
}

async fn try_subscribe_existing(
    endpoint: &str,
    cursor: Option<EventStreamCursor>,
) -> Option<DaemonStream> {
    if !handshake_matches(endpoint).await {
        return None;
    }
    match subscribe_events(endpoint, cursor).await {
        Ok(sub) => Some(sub),
        Err(err) => {
            tracing::debug!(
                key = err.key.as_key(),
                detail = err.detail_code.as_deref().unwrap_or(""),
                "event reconnect subscribe to running daemon failed"
            );
            None
        }
    }
}

fn is_terminal_relaunch_error(err: &BistreError) -> bool {
    is_handshake_auth_error(err)
        || matches!(
            err.detail_code.as_deref(),
            Some("relaunch_circuit_open" | DAEMON_DOWNGRADE_BLOCKED | DAEMON_VERSION_UNPARSEABLE)
        )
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
        Err(err) if is_terminal_relaunch_error(&err) => Err(err),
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
                Err(err) => {
                    let detail = err
                        .detail_code
                        .unwrap_or_else(|| "relaunch_circuit_open".to_owned());
                    return FastReconnectOutcome::Exhausted { detail };
                }
            }
        }
    }
    FastReconnectOutcome::Exhausted {
        detail: "daemon_lost".to_owned(),
    }
}

async fn slow_probe_until_reconnected(
    cfg: &FollowConfig,
    cursor: Option<EventStreamCursor>,
    shutdown_rx: &mut watch::Receiver<bool>,
) -> Option<DaemonStream> {
    let (slow_initial, slow_max) = cfg.timings.clamped_slow_bounds();
    let mut delay = slow_initial;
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
        if !woken {
            delay = delay.saturating_mul(2).min(slow_max);
            continue;
        }
        delay = slow_initial;
        let Some(_) = cfg.relaunch.as_ref() else {
            emit_disconnected(&cfg.tx, cfg.sequenced_tx.as_ref(), "daemon_lost");
            continue;
        };
        match attempt_relaunch_subscribe(cfg, cursor).await {
            Ok(Some(sub)) => return Some(sub),
            Ok(None) => emit_disconnected(&cfg.tx, cfg.sequenced_tx.as_ref(), "daemon_lost"),
            Err(err) => {
                let detail = err
                    .detail_code
                    .as_deref()
                    .unwrap_or("relaunch_circuit_open");
                emit_disconnected(&cfg.tx, cfg.sequenced_tx.as_ref(), detail);
            }
        }
    }
}
