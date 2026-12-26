//! Event-driven cancellation and OS-resume stall watchers for active provider streams.

use std::sync::LazyLock;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

/// Watch channel bumped each time the app comes back to the foreground or the system wakes
/// (zero periodic timer wakeups while silent).
static RESUME_WATCH: LazyLock<tokio::sync::watch::Sender<u64>> =
    LazyLock::new(|| tokio::sync::watch::channel(0_u64).0);

/// Watch channel bumped whenever any active run's cancel flag is triggered (zero busy polling).
static CANCEL_WATCH: LazyLock<tokio::sync::watch::Sender<u64>> =
    LazyLock::new(|| tokio::sync::watch::channel(0_u64).0);

/// How long a stream may have been silent before a resume ends it. A live stream sends
/// something well within this; one that died while the app was away never will.
#[cfg(not(test))]
const RESUME_STALL_AFTER: Duration = Duration::from_secs(15);
#[cfg(test)]
const RESUME_STALL_AFTER: Duration = Duration::from_millis(500);

pub(super) fn resume_epoch() -> u64 {
    *RESUME_WATCH.borrow()
}

/// The app came back (or the system woke); streams silent for longer than
/// [`RESUME_STALL_AFTER`] end now instead of waiting out their idle timeout.
pub(crate) fn note_app_resumed() {
    RESUME_WATCH.send_modify(|v| *v = v.wrapping_add(1));
}

/// Sets `flag` and immediately wakes every [`until_cancelled`] waiter via `tokio::sync::watch`.
pub(crate) fn trigger_cancel(flag: &AtomicBool) {
    flag.store(true, Ordering::SeqCst);
    CANCEL_WATCH.send_modify(|v| *v = v.wrapping_add(1));
}

/// Resolves once a resume happened after `seen_epoch` while the stream had been silent for
/// [`RESUME_STALL_AFTER`] since `last_byte` (event-driven; zero busy polling).
pub(super) async fn stalled_across_resume(seen_epoch: u64, last_byte: Instant) {
    let mut rx = RESUME_WATCH.subscribe();
    loop {
        if *rx.borrow_and_update() != seen_epoch {
            if let Some(rem) = RESUME_STALL_AFTER.checked_sub(last_byte.elapsed()) {
                tokio::time::sleep(rem).await;
            }
            return;
        }
        if rx.changed().await.is_err() {
            std::future::pending::<()>().await;
        }
    }
}

/// Resolves once `flag` is set without periodic timer polling.
pub(crate) async fn until_cancelled(flag: &AtomicBool) {
    let mut rx = CANCEL_WATCH.subscribe();
    loop {
        if flag.load(Ordering::SeqCst) {
            return;
        }
        if rx.changed().await.is_err() {
            std::future::pending::<()>().await;
        }
    }
}
