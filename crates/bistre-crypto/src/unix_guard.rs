//! Pure-safe lifecycle-coupled Unix process-group containment guard (`ADR-0010`).

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

/// Lifecycle-coupled Unix process-group containment guard.
///
/// Shares an `armed` flag with the child handle so `try_wait` / `wait` disarm PGID signaling
/// immediately when the child is reaped, preventing `Drop` from ever signaling a recycled PGID.
#[derive(Debug)]
pub struct UnixProcessGroupGuard {
    pgid: u32,
    #[cfg(target_os = "linux")]
    pidfd: Option<std::os::fd::OwnedFd>,
    armed: Arc<AtomicBool>,
}

impl UnixProcessGroupGuard {
    /// Creates an armed guard for child process group `pgid`, attaching a Linux `pidfd` when available.
    pub fn new(pgid: u32, armed: Arc<AtomicBool>) -> Self {
        Self {
            pgid,
            #[cfg(target_os = "linux")]
            pidfd: crate::containment::try_open_pidfd(pgid),
            armed,
        }
    }

    /// Returns `true` when PGID signaling is still armed (the child has not been reaped).
    pub fn is_armed(&self) -> bool {
        self.armed.load(Ordering::Acquire)
    }

    /// Returns `true` when a kernel `pidfd` is attached to this guard.
    #[cfg(target_os = "linux")]
    pub fn has_pidfd(&self) -> bool {
        self.pidfd.is_some()
    }

    /// Disarms PGID signaling (called when the child has been reaped).
    pub fn disarm(&self) {
        self.armed.store(false, Ordering::Release);
    }

    /// Sends `SIGKILL` to the process group if still armed; returns `false` if already disarmed.
    pub fn kill_tree(&self) -> bool {
        if !self.armed.load(Ordering::Acquire) {
            return false;
        }
        crate::containment::kill_process_group(self.pgid)
    }
}

impl Drop for UnixProcessGroupGuard {
    fn drop(&mut self) {
        if self.armed.swap(false, Ordering::AcqRel) {
            let _killed = crate::containment::kill_process_group(self.pgid);
        }
    }
}
