//! Event-driven cancellation and OS-resume stall watchers (re-exported from `bistre_runtime::cancel`).

use std::time::{Duration, Instant};

pub use bistre_runtime::cancel::AtomicStopSignal;
pub(crate) use bistre_runtime::cancel::{
    RunStopReason, note_app_resumed, resume_epoch, subscribe_resume_watch, trigger_cancel,
    trigger_suspend_pause, until_cancelled,
};

/// How long a stream may have been silent before a resume ends it. A live stream sends
/// something well within this; one that died while the app was away never will.
#[cfg(not(test))]
const RESUME_STALL_AFTER: Duration = Duration::from_secs(15);
#[cfg(test)]
const RESUME_STALL_AFTER: Duration = Duration::from_millis(500);

pub(super) async fn stalled_across_resume_on(
    rx: &mut tokio::sync::watch::Receiver<u64>,
    seen_epoch: u64,
    last_byte: Instant,
) {
    bistre_runtime::cancel::stalled_across_resume_on(rx, seen_epoch, last_byte, RESUME_STALL_AFTER)
        .await;
}
