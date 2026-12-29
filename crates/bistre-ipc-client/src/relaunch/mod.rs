//! Single-flight daemon relaunch coordination, crash-loop circuit breaker,
//! protocol-versioned handshake verification, and jittered event-stream reconnect.

mod follower;

use std::collections::VecDeque;
use std::path::Path;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant};

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};
use parking_lot::Mutex;

use crate::DaemonRelauncher;
pub use crate::handshake::{DaemonHandshake, probe_handshake};
use crate::handshake::{handshake_matches, probe_handshake_match};
use crate::locks::{DAEMON_START_WAIT, StartupLock, probe_daemon_health_opt, wait_until};

#[cfg(test)]
use follower::emit_both;
pub use follower::{
    FailoverHook, FollowConfig, SLOW_PROBE_INITIAL_DELAY, SLOW_PROBE_MAX_DELAY, SupervisorTimings,
    follow_events, follow_events_deferred, subscribe_events,
};

/// Daemon restarts allowed within [`RELAUNCH_WINDOW`] before tripping the circuit breaker.
pub const MAX_RELAUNCHES: usize = 3;
/// Sliding window for the crash-loop relaunch circuit breaker (3 restarts / 60s).
pub const RELAUNCH_WINDOW: Duration = Duration::from_mins(1);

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
        if probe_handshake_match(endpoint).await? {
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
        let ready = wait_until(DAEMON_START_WAIT, || handshake_matches(endpoint), true).await;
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

    /// Returns `true` when the crash-loop relaunch budget is currently exhausted.
    #[must_use]
    pub fn is_circuit_open(&self) -> bool {
        let now = Instant::now();
        let mut guard = self.history.lock();
        prune_expired_launches(&mut guard, now);
        guard.len() >= MAX_RELAUNCHES
    }

    fn try_consume_budget(&self) -> bool {
        let now = Instant::now();
        let mut guard = self.history.lock();
        prune_expired_launches(&mut guard, now);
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

fn prune_expired_launches(history: &mut VecDeque<Instant>, now: Instant) {
    while history
        .front()
        .is_some_and(|t| now.duration_since(*t) > RELAUNCH_WINDOW)
    {
        history.pop_front();
    }
}

#[cfg(test)]
mod tests;
