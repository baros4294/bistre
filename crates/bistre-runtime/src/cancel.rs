//! Event-driven cancellation and OS-resume stall watchers for active runs and streams.

use std::sync::LazyLock;
use std::sync::atomic::{AtomicU8, Ordering};
use std::time::{Duration, Instant};

/// Typed reason an active run worker was asked to stop.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub enum RunStopReason {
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
/// Each signal owns a dedicated `tokio::sync::Notify` so cancelling one run wakes only
/// waiters subscribed to that run (zero cross-run thundering herd).
/// `UserCancel` is monotonic and sticky: once set, `SuspendPause` cannot downgrade it,
/// while an explicit `UserCancel` overrides `SuspendPause`.
#[derive(Debug)]
pub struct AtomicStopSignal {
    reason: AtomicU8,
    notify: tokio::sync::Notify,
}

impl Default for AtomicStopSignal {
    fn default() -> Self {
        Self::new()
    }
}

impl AtomicStopSignal {
    /// Creates an unsignaled stop handle (`RunStopReason::None`).
    pub const fn new() -> Self {
        Self {
            reason: AtomicU8::new(RunStopReason::None as u8),
            notify: tokio::sync::Notify::const_new(),
        }
    }

    /// Creates a stop handle initialized with `reason`.
    pub const fn with_reason(reason: RunStopReason) -> Self {
        Self {
            reason: AtomicU8::new(reason as u8),
            notify: tokio::sync::Notify::const_new(),
        }
    }

    /// Reads the current stop reason with `SeqCst` ordering.
    pub fn load(&self) -> RunStopReason {
        RunStopReason::from_u8(self.reason.load(Ordering::SeqCst))
    }

    /// Returns `true` when any stop reason (`UserCancel` or `SuspendPause`) has been set.
    pub fn is_stopped(&self) -> bool {
        self.load() != RunStopReason::None
    }

    /// Returns `true` when `SuspendPause` is active and `UserCancel` has not overridden it.
    pub fn is_suspend_paused(&self) -> bool {
        self.load() == RunStopReason::SuspendPause
    }

    /// Marks `UserCancel` (overriding `None` or `SuspendPause`) and wakes all waiters.
    pub fn request_user_cancel(&self) {
        self.reason
            .store(RunStopReason::UserCancel as u8, Ordering::SeqCst);
        self.notify.notify_waiters();
    }

    /// Marks `SuspendPause` if still `None` (never downgrading `UserCancel`) and wakes all waiters.
    pub fn request_suspend_pause(&self) {
        let _prev = self.reason.compare_exchange(
            RunStopReason::None as u8,
            RunStopReason::SuspendPause as u8,
            Ordering::SeqCst,
            Ordering::SeqCst,
        );
        self.notify.notify_waiters();
    }

    /// Applies `reason` using the standard precedence rules.
    pub fn trigger(&self, reason: RunStopReason) {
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

/// Returns the current OS/app resume epoch counter.
pub fn resume_epoch() -> u64 {
    *RESUME_WATCH.borrow()
}

/// Subscribes once to the OS/app resume watch channel so hot loops can reuse a single receiver.
pub fn subscribe_resume_watch() -> tokio::sync::watch::Receiver<u64> {
    RESUME_WATCH.subscribe()
}

/// The app came back (or the system woke); streams silent for longer than
/// the caller's stall threshold end now instead of waiting out their idle timeout.
pub fn note_app_resumed() {
    RESUME_WATCH.send_modify(|v| *v = v.wrapping_add(1));
}

/// Sets `UserCancel` on `signal` and immediately wakes every [`until_cancelled`] waiter.
pub fn trigger_cancel(signal: &AtomicStopSignal) {
    signal.request_user_cancel();
}

/// Sets `SuspendPause` on `signal` (without downgrading `UserCancel`) and wakes waiters.
pub fn trigger_suspend_pause(signal: &AtomicStopSignal) {
    signal.request_suspend_pause();
}

/// Resolves once a resume happened after `seen_epoch` while the stream had been silent for
/// `stall_after` since `last_byte`, reusing a caller-owned `watch::Receiver<u64>`.
pub async fn stalled_across_resume_on(
    rx: &mut tokio::sync::watch::Receiver<u64>,
    seen_epoch: u64,
    last_byte: Instant,
    stall_after: Duration,
) {
    loop {
        if *rx.borrow_and_update() != seen_epoch {
            if let Some(rem) = stall_after.checked_sub(last_byte.elapsed()) {
                tokio::time::sleep(rem).await;
            }
            return;
        }
        if rx.changed().await.is_err() {
            std::future::pending::<()>().await;
        }
    }
}

/// Resolves once a resume happened after `seen_epoch` while the stream had been silent for
/// `stall_after` since `last_byte` (event-driven; zero busy polling).
pub async fn stalled_across_resume(seen_epoch: u64, last_byte: Instant, stall_after: Duration) {
    let mut rx = RESUME_WATCH.subscribe();
    stalled_across_resume_on(&mut rx, seen_epoch, last_byte, stall_after).await;
}

/// Resolves once any stop reason (`UserCancel` or `SuspendPause`) is set on `signal`.
pub async fn until_cancelled(signal: &AtomicStopSignal) {
    loop {
        let notified = signal.notify.notified();
        tokio::pin!(notified);
        notified.as_mut().enable();
        if signal.is_stopped() {
            return;
        }
        notified.await;
    }
}
