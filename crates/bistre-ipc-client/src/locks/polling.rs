//! Bounded exponential-backoff polling, daemon health/version probing, and outdated-daemon stop.

use std::future::Future;
use std::path::Path;
use std::time::Duration;

use bistre_protocol::{
    AppHealthSnapshot, BistreError, BistreResult, DiagnosticKey, IPC_PROTOCOL_VERSION,
};

use super::{
    CORE_VERSION, DAEMON_DOWNGRADE_BLOCKED, DAEMON_START_WAIT, DAEMON_VERSION_UNPARSEABLE,
    WriterLock,
};
use crate::client::{probe_daemon_alive, request_daemon_shutdown};
use crate::handshake::{
    DaemonVersionRelation, compare_daemon_version, is_daemon_absent_error, probe_handshake,
};

/// Single-connection startup probe combining liveness, ordered protocol/semver settling,
/// and initial health fetch: returns `Ok(Some(health))` when a compatible daemon is already running,
/// `Ok(None)` when absent or after an older daemon releases `daemon.lock`, or an error when a newer,
/// unparseable, untrusted, or unresponsive daemon blocks replacement.
pub async fn probe_daemon_health(
    endpoint: &str,
    data_dir: &Path,
) -> BistreResult<Option<AppHealthSnapshot>> {
    probe_daemon_health_opt(endpoint, Some(data_dir)).await
}

pub(crate) async fn probe_daemon_health_opt(
    endpoint: &str,
    data_dir: Option<&Path>,
) -> BistreResult<Option<AppHealthSnapshot>> {
    probe_daemon_health_with_target(endpoint, data_dir, IPC_PROTOCOL_VERSION, CORE_VERSION).await
}

pub(crate) async fn probe_daemon_health_with_target(
    endpoint: &str,
    data_dir: Option<&Path>,
    client_protocol: u32,
    client_core: &str,
) -> BistreResult<Option<AppHealthSnapshot>> {
    let handshake = match probe_handshake(endpoint).await {
        Ok(handshake) => handshake,
        Err(err) if is_daemon_absent_error(&err) => return Ok(None),
        Err(err) => return Err(err),
    };
    match compare_daemon_version(
        handshake.protocol_version,
        &handshake.core_version,
        client_protocol,
        client_core,
    ) {
        DaemonVersionRelation::Compatible => handshake
            .health
            .map(Some)
            .ok_or_else(|| BistreError::with_detail(DiagnosticKey::InternalError, "rpc_decode")),
        DaemonVersionRelation::DaemonOlder => {
            tracing::info!(
                daemon = %handshake.core_version,
                protocol = handshake.protocol_version,
                app = client_core,
                expected_protocol = client_protocol,
                "requesting outdated daemon shutdown before restart"
            );
            stop_outdated_daemon(endpoint, data_dir).await?;
            Ok(None)
        }
        DaemonVersionRelation::DaemonNewer => {
            tracing::warn!(
                daemon = %handshake.core_version,
                protocol = handshake.protocol_version,
                app = client_core,
                expected_protocol = client_protocol,
                "refusing to downgrade newer running daemon"
            );
            Err(BistreError::with_detail(
                DiagnosticKey::DaemonUnavailable,
                DAEMON_DOWNGRADE_BLOCKED,
            ))
        }
        DaemonVersionRelation::Unparseable => {
            tracing::warn!(
                daemon = %handshake.core_version,
                protocol = handshake.protocol_version,
                app = client_core,
                "refusing to replace daemon with unparseable version"
            );
            Err(BistreError::with_detail(
                DiagnosticKey::DaemonUnavailable,
                DAEMON_VERSION_UNPARSEABLE,
            ))
        }
    }
}

/// Checks whether `daemon.lock` in `data_dir` is currently unlocked via `spawn_blocking`.
pub(crate) async fn writer_lock_is_free(data_dir: &Path) -> bool {
    let dir = data_dir.to_path_buf();
    match crate::task_spawn::spawn_blocking_erased(move || WriterLock::try_acquire(&dir)).await {
        Ok(Ok(Some(_))) => true,
        Ok(Ok(None)) => false,
        Ok(Err(err)) => {
            tracing::warn!(
                key = err.key.as_key(),
                detail = err.detail_code.as_deref().unwrap_or(""),
                "writer lock probe failed"
            );
            false
        }
        Err(err) => {
            tracing::warn!(error = %err, "writer lock probe task join failed");
            false
        }
    }
}

/// Polls `WriterLock::try_acquire` off worker threads until `daemon.lock` is free or `limit` elapses.
pub(crate) async fn wait_until_writer_lock_free(data_dir: &Path, limit: Duration) -> bool {
    wait_until(limit, || writer_lock_is_free(data_dir), true).await
}

/// Exponential backoff schedule for bounded async polling loops.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PollBackoff {
    pub initial: Duration,
    pub max: Duration,
}

impl PollBackoff {
    /// Fast local readiness and lock polling schedule (5 ms doubling to 50 ms).
    pub const FAST: Self = Self::new(Duration::from_millis(5), Duration::from_millis(50));
    /// Graceful daemon shutdown polling schedule (25 ms doubling to 250 ms).
    pub const SHUTDOWN: Self = Self::new(Duration::from_millis(25), Duration::from_millis(250));

    /// Creates a backoff schedule whose cap is at least `initial`.
    #[must_use]
    pub const fn new(initial: Duration, max: Duration) -> Self {
        let max = if max.as_nanos() < initial.as_nanos() {
            initial
        } else {
            max
        };
        Self { initial, max }
    }
}

/// Polls `probe` with exponential backoff until it returns `Some(value)` or `limit` elapses.
///
/// Clamps the final sleep to remaining time so callers neither oversleep past `limit` nor skip
/// a final probe at the deadline.
pub async fn poll_until_some<T, F, Fut>(
    backoff: PollBackoff,
    limit: Duration,
    mut probe: F,
) -> Option<T>
where
    F: FnMut() -> Fut,
    Fut: Future<Output = Option<T>>,
{
    let deadline = tokio::time::Instant::now() + limit;
    let min_step = Duration::from_nanos(1);
    let max = backoff.max.max(backoff.initial).max(min_step);
    let mut pause = backoff.initial.max(min_step).min(max);
    loop {
        if let Some(value) = probe().await {
            return Some(value);
        }
        let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
        if remaining.is_zero() {
            return None;
        }
        tokio::time::sleep(pause.min(remaining)).await;
        pause = pause.saturating_mul(2).min(max);
    }
}

/// Polls with `backoff` until the daemon at `endpoint` stops answering and, when `data_dir` is
/// provided, releases `daemon.lock`.
pub async fn wait_for_daemon_stop(
    endpoint: &str,
    data_dir: Option<&Path>,
    backoff: PollBackoff,
    limit: Duration,
) -> bool {
    poll_until_some(backoff, limit, || async {
        if probe_daemon_alive(endpoint).await {
            return None;
        }
        match data_dir {
            Some(dir) => writer_lock_is_free(dir).await.then_some(()),
            None => Some(()),
        }
    })
    .await
    .is_some()
}

pub(crate) async fn stop_outdated_daemon(
    endpoint: &str,
    data_dir: Option<&Path>,
) -> BistreResult<()> {
    if let Err(err) = request_daemon_shutdown(endpoint).await {
        tracing::debug!(
            key = err.key.as_key(),
            "outdated daemon shutdown RPC failed"
        );
    }
    if wait_for_daemon_stop(endpoint, data_dir, PollBackoff::FAST, DAEMON_START_WAIT).await {
        return Ok(());
    }
    Err(BistreError::with_detail(
        DiagnosticKey::DaemonUnavailable,
        "daemon_version_mismatch",
    ))
}

/// Polls (5 ms -> 10 ms -> 20 ms -> 40 ms -> 50 ms cap) until a newly spawned daemon answers a
/// compatible versioned handshake, returning its initial [`AppHealthSnapshot`].
pub async fn wait_until_daemon_ready(endpoint: &str, limit: Duration) -> Option<AppHealthSnapshot> {
    poll_until_some(PollBackoff::FAST, limit, || async {
        let Ok(handshake) = probe_handshake(endpoint).await else {
            return None;
        };
        let compatible = compare_daemon_version(
            handshake.protocol_version,
            &handshake.core_version,
            IPC_PROTOCOL_VERSION,
            CORE_VERSION,
        ) == DaemonVersionRelation::Compatible;
        compatible.then_some(handshake.health).flatten()
    })
    .await
}

/// Waits (backoff 5 ms doubling to 50 ms) until `check` returns `want`, at most `limit`.
pub async fn wait_until<F, Fut>(limit: Duration, mut check: F, want: bool) -> bool
where
    F: FnMut() -> Fut,
    Fut: Future<Output = bool>,
{
    poll_until_some(PollBackoff::FAST, limit, || {
        let fut = check();
        async move { (fut.await == want).then_some(()) }
    })
    .await
    .is_some()
}
