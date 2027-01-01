//! Pure, cross-platform Win32 power-request policy core and suspend/endsession logic.

use std::sync::{Mutex, mpsc};

use bistre_platform::power::{PowerGuardBackend, PowerLeasePolicy};
use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, SystemPowerEvent, lock_or_recover,
};
use tokio::sync::watch;

const WIN32_PBT_APMSUSPEND: u32 = 0x0004;
const WIN32_PBT_APMRESUMESUSPEND: u32 = 0x0007;
const WIN32_PBT_APMRESUMEAUTOMATIC: u32 = 0x0012;
const REQ_DISPLAY: i32 = 0;
const REQ_SYSTEM: i32 = 1;
const REQ_EXECUTION: i32 = 3;

pub(crate) trait Win32PowerOps: Send + Sync + std::fmt::Debug {
    fn create_request(&self, reason: &str) -> Option<isize>;
    fn set_request(&self, handle: isize, kind: i32, active: bool) -> bool;
    fn close_handle(&self, handle: isize);
    fn ac_line_status(&self) -> Option<u8>;
}

pub(super) const fn classify_suspend_event(event_type: u32) -> Option<SystemPowerEvent> {
    match event_type {
        WIN32_PBT_APMSUSPEND => Some(SystemPowerEvent::WillSuspend),
        WIN32_PBT_APMRESUMEAUTOMATIC | WIN32_PBT_APMRESUMESUSPEND => {
            Some(SystemPowerEvent::DidResume)
        }
        _ => None,
    }
}

pub(super) fn handle_endsession_signal(
    shutdown: &watch::Sender<bool>,
    urgent_budget: &watch::Sender<Option<crate::ShutdownBudget>>,
    drain_done_rx: &mpsc::Receiver<()>,
    budget: crate::ShutdownBudget,
) -> bool {
    urgent_budget.send_replace(Some(budget));
    shutdown.send_replace(true);
    drain_done_rx
        .recv_timeout(budget.remaining())
        .map_err(|err| tracing::warn!(?err, "windows endsession wal drain wait timed out"))
        .is_ok()
}

/// Win32 power-request inhibitor registered into `bistre-core`'s `PowerCoordinator`.
#[derive(Debug)]
pub(crate) struct Win32PowerGuardCore<O: Win32PowerOps> {
    active: Mutex<Option<(isize, bool)>>,
    ops: O,
}

impl<O: Win32PowerOps> Win32PowerGuardCore<O> {
    pub(super) fn with_ops(ops: O) -> Self {
        Self {
            active: Mutex::new(None),
            ops,
        }
    }
}

impl<O: Win32PowerOps> Drop for Win32PowerGuardCore<O> {
    fn drop(&mut self) {
        self.release();
    }
}

impl<O: Win32PowerOps> PowerGuardBackend for Win32PowerGuardCore<O> {
    fn platform_name(&self) -> &'static str {
        "windows"
    }

    fn acquire(&self, policy: PowerLeasePolicy, reason: &str) -> BistreResult<bool> {
        self.release();
        if !policy.keep_awake_while_running {
            return Ok(false);
        }
        let Some(handle) = self.ops.create_request(reason) else {
            return Err(BistreError::new(DiagnosticKey::PowerGuardDegraded));
        };
        let sys_ok = self.ops.set_request(handle, REQ_SYSTEM, true);
        let exec_ok = self.ops.set_request(handle, REQ_EXECUTION, true);
        if !sys_ok && !exec_ok {
            self.ops.close_handle(handle);
            return Err(BistreError::new(DiagnosticKey::PowerGuardDegraded));
        }
        let display =
            policy.windows_keep_awake_on_battery && self.ops.set_request(handle, REQ_DISPLAY, true);
        *lock_or_recover(&self.active, "active") = Some((handle, display));
        Ok(true)
    }

    fn release(&self) {
        if let Some((raw, display)) = lock_or_recover(&self.active, "active").take() {
            for kind in [REQ_SYSTEM, REQ_EXECUTION, REQ_DISPLAY] {
                if kind != REQ_DISPLAY || display {
                    let _cleared = self.ops.set_request(raw, kind, false);
                }
            }
            self.ops.close_handle(raw);
        }
    }

    fn is_on_ac_power(&self) -> bool {
        self.ops.ac_line_status().is_none_or(|ac| ac != 0)
    }
}

#[cfg(test)]
#[path = "power_win32_tests.rs"]
mod tests;
