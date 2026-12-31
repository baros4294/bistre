//! Pure-safe lifecycle-coupled Unix process-group containment guard (`ADR-0010`).

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

/// Lifecycle-coupled Unix process-group containment guard.
///
/// Shares an `armed` flag with the child handle so `try_wait`, `wait`, and `kill` terminate the
/// process group while the unreaped child pins the PGID and disarm before reaping, preventing
/// `Drop` from ever signaling a recycled PGID.
#[derive(Debug)]
pub struct UnixProcessGroupGuard {
    pgid: u32,
    armed: Arc<AtomicBool>,
}

impl UnixProcessGroupGuard {
    /// Creates an armed guard for child process group `pgid`.
    pub fn new(pgid: u32, armed: Arc<AtomicBool>) -> Self {
        Self { pgid, armed }
    }

    /// Returns `true` when PGID signaling is still armed (the child has not been reaped).
    pub fn is_armed(&self) -> bool {
        self.armed.load(Ordering::Acquire)
    }

    /// Disarms PGID signaling (called before the child is reaped).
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
