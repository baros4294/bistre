//! Windows Modern Standby (S0ix) & S3 power-request inhibitor and suspend/resume listener.

use std::sync::{Mutex, mpsc};

use bistre_core::power::{PowerGuardBackend, PowerLeasePolicy};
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

const fn classify_suspend_event(event_type: u32) -> Option<SystemPowerEvent> {
    match event_type {
        WIN32_PBT_APMSUSPEND => Some(SystemPowerEvent::WillSuspend),
        WIN32_PBT_APMRESUMEAUTOMATIC | WIN32_PBT_APMRESUMESUSPEND => {
            Some(SystemPowerEvent::DidResume)
        }
        _ => None,
    }
}

fn handle_endsession_signal(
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
    fn with_ops(ops: O) -> Self {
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

#[cfg(windows)]
fn to_wide_nul(s: &str) -> Vec<u16> {
    s.encode_utf16().chain(core::iter::once(0)).collect()
}

#[cfg(windows)]
#[path = "power_win32_session.rs"]
mod session;

#[cfg(windows)]
mod win32_ffi {
    use std::sync::Arc;

    use bistre_core::power::PowerCoordinator;
    use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};
    use windows_sys::Win32::{
        Foundation as wf,
        System::{Power as wp, SystemServices::POWER_REQUEST_CONTEXT_VERSION, Threading as wt},
        UI::WindowsAndMessaging as wui,
    };

    use super::{Win32PowerGuardCore, Win32PowerOps, classify_suspend_event, to_wide_nul};

    #[derive(Debug, Default)]
    pub(crate) struct SystemWin32PowerOps;
    pub(crate) type Win32PowerGuard = Win32PowerGuardCore<SystemWin32PowerOps>;

    impl Win32PowerGuard {
        pub(crate) fn new() -> Arc<Self> {
            Arc::new(Self::with_ops(SystemWin32PowerOps))
        }
    }

    #[expect(unsafe_code, reason = "Audited Win32 power-request FFI.")]
    impl Win32PowerOps for SystemWin32PowerOps {
        fn create_request(&self, reason: &str) -> Option<isize> {
            let mut wide = to_wide_nul(reason);
            let ctx = wt::REASON_CONTEXT {
                Version: POWER_REQUEST_CONTEXT_VERSION,
                Flags: wt::POWER_REQUEST_CONTEXT_SIMPLE_STRING,
                Reason: wt::REASON_CONTEXT_0 {
                    SimpleReasonString: wide.as_mut_ptr(),
                },
            };
            // SAFETY: `ctx` points to NUL-terminated UTF-16 `wide` valid across this call.
            let handle: wf::HANDLE = unsafe { wp::PowerCreateRequest(&raw const ctx) };
            (!handle.is_null() && handle != wf::INVALID_HANDLE_VALUE).then_some(handle as isize)
        }

        fn set_request(&self, handle: isize, kind: i32, active: bool) -> bool {
            // SAFETY: `handle` is a live handle owned by `Win32PowerGuardCore`.
            let ok = unsafe {
                if active {
                    wp::PowerSetRequest(handle as wf::HANDLE, kind)
                } else {
                    wp::PowerClearRequest(handle as wf::HANDLE, kind)
                }
            } != 0;
            if !active && !ok {
                tracing::debug!("power request was not set");
            }
            ok
        }

        fn close_handle(&self, handle: isize) {
            let raw = handle as wf::HANDLE;
            if !raw.is_null() && raw != wf::INVALID_HANDLE_VALUE {
                // SAFETY: `raw` is a valid non-null power request handle closed once.
                if unsafe { wf::CloseHandle(raw) } == 0 {
                    tracing::debug!("power request handle close failed");
                }
            }
        }

        fn ac_line_status(&self) -> Option<u8> {
            // SAFETY: `SYSTEM_POWER_STATUS` is a POD Win32 struct valid when zeroed.
            let mut st: wp::SYSTEM_POWER_STATUS = unsafe { core::mem::zeroed() };
            // SAFETY: `st` is stack-allocated and properly aligned.
            let ok = unsafe { wp::GetSystemPowerStatus(&raw mut st) } != 0;
            ok.then_some(st.ACLineStatus)
        }
    }

    /// RAII registration guard delivering Windows suspend/resume broadcasts to `PowerCoordinator`.
    #[derive(Debug)]
    pub(crate) struct Win32SuspendWatcher {
        reg_handle: isize,
        ctx_ptr: usize,
    }

    impl Win32SuspendWatcher {
        #[expect(unsafe_code, reason = "Audited Win32 power callback FFI.")]
        pub(crate) fn register(coordinator: Arc<PowerCoordinator>) -> Option<Self> {
            let ctx_raw = Box::into_raw(Box::new(coordinator));
            let mut p = wp::DEVICE_NOTIFY_SUBSCRIBE_PARAMETERS {
                Callback: Some(suspend_resume_callback),
                Context: ctx_raw.cast(),
            };
            let mut reg: *mut core::ffi::c_void = core::ptr::null_mut();
            // SAFETY: `ctx_raw` stays live until `Win32SuspendWatcher::drop` unregisters first.
            let st = unsafe {
                wp::PowerRegisterSuspendResumeNotification(
                    wui::DEVICE_NOTIFY_CALLBACK,
                    (&raw mut p).cast(),
                    &raw mut reg,
                )
            };
            if st != 0 || reg.is_null() {
                // SAFETY: Registration failed; reclaim `ctx_raw` now.
                unsafe { drop(Box::from_raw(ctx_raw)) };
                return None;
            }
            Some(Self {
                reg_handle: reg as wp::HPOWERNOTIFY,
                ctx_ptr: ctx_raw as usize,
            })
        }
    }

    impl Drop for Win32SuspendWatcher {
        #[expect(unsafe_code, reason = "Unregisters Win32 power callback.")]
        fn drop(&mut self) {
            // SAFETY: Unregister completes synchronously before reclaiming `ctx_ptr`.
            unsafe {
                if wp::PowerUnregisterSuspendResumeNotification(self.reg_handle) != 0 {
                    tracing::debug!("suspend/resume notification was already unregistered");
                }
                let ctx = self.ctx_ptr as *mut Arc<PowerCoordinator>;
                if !ctx.is_null() {
                    drop(Box::from_raw(ctx));
                }
            }
        }
    }

    #[expect(unsafe_code, reason = "Extern Win32 suspend/resume callback.")]
    unsafe extern "system" fn suspend_resume_callback(
        context: *const core::ffi::c_void,
        event_type: u32,
        _setting: *const core::ffi::c_void,
    ) -> u32 {
        if !context.is_null()
            && std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                // SAFETY: `context` is the live `Box<Arc<PowerCoordinator>>` from `register`.
                let coord = unsafe { &*context.cast::<Arc<PowerCoordinator>>() };
                if let Some(ev) = classify_suspend_event(event_type) {
                    coord.notify_system_event(ev);
                }
            }))
            .is_err()
        {
            tracing::error!("power_win32 suspend_resume_callback panicked");
        }
        0
    }

    /// Creates one named-pipe instance with the owner-only security descriptor.
    #[expect(unsafe_code, reason = "Audited tokio pipe security FFI (R29).")]
    pub(crate) fn create_owner_only_pipe(
        options: &tokio::net::windows::named_pipe::ServerOptions,
        endpoint: &str,
        security: &mut bistre_crypto::pipe_identity::OwnerOnlyPipeSecurity,
    ) -> BistreResult<tokio::net::windows::named_pipe::NamedPipeServer> {
        // SAFETY: `security` outlives this call; the kernel copies the descriptor.
        unsafe {
            options.create_with_security_attributes_raw(endpoint, security.as_raw_attributes())
        }
        .map_err(|err| {
            tracing::warn!(raw_os_error = err.raw_os_error(), %err, "named pipe creation failed");
            BistreError::new(DiagnosticKey::DaemonUnavailable)
        })
    }
}

#[cfg(windows)]
pub(crate) use session::Win32SessionShutdownWatcher;
#[cfg(windows)]
pub(crate) use win32_ffi::{Win32PowerGuard, Win32SuspendWatcher, create_owner_only_pipe};

#[cfg(test)]
#[path = "power_win32_tests.rs"]
mod tests;
