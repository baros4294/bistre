//! In-process Android lifecycle and safety hooks shared between JNI entrypoints and host tests.
//!
//! Gated behind `#[cfg(feature = "in-process-engine")]` so desktop IPC-only `bistre-ffi` builds
//! never link `bistre-core` or SQLite (`just _guard ffi-isolation`).

use std::collections::HashSet;
use std::sync::mpsc::{self, RecvTimeoutError};
use std::time::Duration;

use bistre_protocol::SystemPowerEvent;

use crate::state::{current_in_process_client, current_in_process_direct};

/// Default bounded timeout (`ms`) for Android FGS `onTimeout` WAL flush and run cancellation.
pub const DEFAULT_ANDROID_HOOK_TIMEOUT_MS: u64 = 1_500;
/// Hard upper bound (`ms`) for synchronous Android JNI lifecycle hooks so Binder/FGS cannot stall.
pub const MAX_ANDROID_HOOK_TIMEOUT_MS: u64 = 5_000;
/// Maximum active runs inspected during a single notification-stop cancellation pass.
const MAX_CANCEL_SCAN_RUNS: u32 = 50;

/// Evaluates Bistre core's canonical secret-path and traversal policy for Android SAF mirroring
/// and Termux staging so Kotlin and Rust never drift.
#[must_use]
pub fn is_forbidden_secret_path_ffi(path: &str) -> bool {
    bistre_core::secret_paths::is_forbidden_secret_path(path)
}

/// Flushes active in-process runs to `sleep_paused` and checkpoints the SQLite WAL within
/// `timeout_ms` on a dedicated worker thread. Returns `true` only when a live in-process engine
/// completed its WAL checkpoint before the deadline.
#[must_use]
pub fn flush_wal_checkpoint_bounded(timeout_ms: u64) -> bool {
    if timeout_ms == 0 {
        return false;
    }
    let Some(engine) = current_in_process_direct() else {
        return false;
    };
    let budget = Duration::from_millis(timeout_ms.clamp(1, MAX_ANDROID_HOOK_TIMEOUT_MS));
    let (tx, rx) = mpsc::sync_channel::<bool>(1);
    let spawned = std::thread::Builder::new()
        .name("bistre-wal-flush".to_owned())
        .spawn(move || {
            if let Err(err) = engine.reconcile_power_event(SystemPowerEvent::OsTimeoutImminent) {
                tracing::warn!(
                    key = err.key.as_key(),
                    "failed to mark active runs sleep_paused before WAL flush"
                );
            }
            let flushed = match engine.storage().checkpoint_wal_lightweight() {
                Ok(_) => true,
                Err(err) => {
                    tracing::warn!(
                        key = err.key.as_key(),
                        "bounded WAL checkpoint flush failed"
                    );
                    false
                }
            };
            if tx.send(flushed).is_err() {
                tracing::debug!("WAL flush caller timed out before completion");
            }
        });
    if let Err(err) = spawned {
        tracing::warn!(%err, "could not spawn WAL flush worker thread");
        return false;
    }
    match rx.recv_timeout(budget) {
        Ok(flushed) => flushed,
        Err(RecvTimeoutError::Timeout) => {
            tracing::warn!(timeout_ms, "bounded WAL checkpoint flush hit deadline");
            false
        }
        Err(RecvTimeoutError::Disconnected) => {
            tracing::warn!("WAL flush worker disconnected before reporting result");
            false
        }
    }
}

/// Cancels every currently active in-process agent run within `timeout_ms` on a dedicated worker
/// thread (invoked by `BistreAgentService` when the user taps the notification Stop action).
#[must_use]
pub fn cancel_active_runs_bounded(timeout_ms: u64) -> u32 {
    if timeout_ms == 0 {
        return 0;
    }
    let Some(client) = current_in_process_client() else {
        return 0;
    };
    let budget = Duration::from_millis(timeout_ms.clamp(1, MAX_ANDROID_HOOK_TIMEOUT_MS));
    let (tx, rx) = mpsc::sync_channel::<u32>(1);
    let spawned = std::thread::Builder::new()
        .name("bistre-run-cancel".to_owned())
        .spawn(move || {
            let count = cancel_active_runs_blocking(client.as_ref());
            if tx.send(count).is_err() {
                tracing::debug!("run cancel caller timed out before completion");
            }
        });
    if let Err(err) = spawned {
        tracing::warn!(%err, "could not spawn run cancel worker thread");
        return 0;
    }
    match rx.recv_timeout(budget) {
        Ok(cancelled) => cancelled,
        Err(RecvTimeoutError::Timeout) => {
            tracing::warn!(timeout_ms, "bounded active-run cancel hit deadline");
            0
        }
        Err(RecvTimeoutError::Disconnected) => {
            tracing::warn!("run cancel worker disconnected before reporting result");
            0
        }
    }
}

fn build_cancel_runtime() -> std::io::Result<tokio::runtime::Runtime> {
    tokio::runtime::Builder::new_current_thread()
        .enable_io()
        .enable_time()
        .build()
}

fn cancel_active_runs_blocking(client: &dyn bistre_core::EngineClient) -> u32 {
    let runtime = match build_cancel_runtime() {
        Ok(rt) => rt,
        Err(err) => {
            tracing::warn!(%err, "failed to create bounded runtime for run cancellation");
            return 0;
        }
    };
    runtime.block_on(async {
        let runs = match client
            .list_agent_runs(None, true, MAX_CANCEL_SCAN_RUNS)
            .await
        {
            Ok(list) => list,
            Err(err) => {
                tracing::warn!(
                    key = err.key.as_key(),
                    "failed to list active runs for cancel"
                );
                return 0;
            }
        };
        let mut seen = HashSet::with_capacity(runs.len());
        let mut cancelled = 0_u32;
        for run in runs {
            if !seen.insert(run.thread_id.clone()) {
                continue;
            }
            match client.cancel_active_run(run.thread_id).await {
                Ok(true) => cancelled = cancelled.saturating_add(1),
                Ok(false) => {}
                Err(err) => {
                    tracing::warn!(key = err.key.as_key(), "failed to cancel active run");
                }
            }
        }
        cancelled
    })
}

#[cfg(test)]
#[path = "android_hooks_tests.rs"]
mod tests;
