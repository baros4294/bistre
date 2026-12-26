//! Event-driven cancellation and OS-resume stall watchers for active provider streams.

use std::sync::LazyLock;
use std::sync::atomic::{AtomicU8, Ordering};
use std::time::{Duration, Instant};

/// Typed reason an active run worker was asked to stop.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub(crate) enum RunStopReason {
    /// Run is active and has not been signaled to stop.
    None = 0,
    /// Explicit user Stop/Cancel, thread replacement, or engine shutdown.
    UserCancel = 1,
    /// OS suspend or mobile background timeout; durable run is checkpointed to `SleepPaused`.
    SuspendPause = 2,
}

impl RunStopReason {
    const fn from_u8(raw: u8) -> Self {
        match raw {
            0 => Self::None,
            2 => Self::SuspendPause,
            _ => Self::UserCancel,
        }
    }
}

/// Lock-free typed stop signal shared between a live run worker and engine coordinators.
///
/// `UserCancel` is monotonic and sticky: once set, `SuspendPause` cannot downgrade it,
/// while an explicit `UserCancel` overrides `SuspendPause`.
#[derive(Debug, Default)]
pub struct AtomicStopSignal(AtomicU8);

impl AtomicStopSignal {
    /// Creates an unsignaled stop handle (`RunStopReason::None`).
    pub const fn new() -> Self {
        Self(AtomicU8::new(RunStopReason::None as u8))
    }

    /// Creates a stop handle initialized with `reason`.
    pub(crate) const fn with_reason(reason: RunStopReason) -> Self {
        Self(AtomicU8::new(reason as u8))
    }

    /// Reads the current stop reason with `SeqCst` ordering.
    pub(crate) fn load(&self) -> RunStopReason {
        RunStopReason::from_u8(self.0.load(Ordering::SeqCst))
    }

    /// Returns `true` when any stop reason (`UserCancel` or `SuspendPause`) has been set.
    pub(crate) fn is_stopped(&self) -> bool {
        self.load() != RunStopReason::None
    }

    /// Returns `true` when `SuspendPause` is active and `UserCancel` has not overridden it.
    pub(crate) fn is_suspend_paused(&self) -> bool {
        self.load() == RunStopReason::SuspendPause
    }

    /// Marks `UserCancel` (overriding `None` or `SuspendPause`) and wakes all waiters.
    pub(crate) fn request_user_cancel(&self) {
        self.0
            .store(RunStopReason::UserCancel as u8, Ordering::SeqCst);
        CANCEL_WATCH.send_modify(|v| *v = v.wrapping_add(1));
    }

    /// Marks `SuspendPause` if still `None` (never downgrading `UserCancel`) and wakes all waiters.
    pub(crate) fn request_suspend_pause(&self) {
        let _prev = self.0.compare_exchange(
            RunStopReason::None as u8,
            RunStopReason::SuspendPause as u8,
            Ordering::SeqCst,
            Ordering::SeqCst,
        );
        CANCEL_WATCH.send_modify(|v| *v = v.wrapping_add(1));
    }

    /// Applies `reason` using the standard precedence rules.
    pub(crate) fn trigger(&self, reason: RunStopReason) {
        match reason {
            RunStopReason::None => {}
            RunStopReason::UserCancel => self.request_user_cancel(),
            RunStopReason::SuspendPause => self.request_suspend_pause(),
        }
    }
}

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

/// Sets `UserCancel` on `signal` and immediately wakes every [`until_cancelled`] waiter.
pub(crate) fn trigger_cancel(signal: &AtomicStopSignal) {
    signal.request_user_cancel();
}

/// Sets `SuspendPause` on `signal` (without downgrading `UserCancel`) and wakes waiters.
pub(crate) fn trigger_suspend_pause(signal: &AtomicStopSignal) {
    signal.request_suspend_pause();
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

/// Resolves once any stop reason (`UserCancel` or `SuspendPause`) is set on `signal`.
pub(crate) async fn until_cancelled(signal: &AtomicStopSignal) {
    let mut rx = CANCEL_WATCH.subscribe();
    loop {
        if signal.is_stopped() {
            return;
        }
        if rx.changed().await.is_err() {
            std::future::pending::<()>().await;
        }
    }
}
