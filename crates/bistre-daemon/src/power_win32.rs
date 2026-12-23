//! Windows Modern Standby (S0ix) & S3 power-request inhibitor and suspend/resume listener.
//!
//! Uses `PowerCreateRequest` with BOTH `PowerRequestSystemRequired` (`[SYSTEM]`) and
//! `PowerRequestExecutionRequired` (`[EXECUTION]`), plus opt-in `PowerRequestDisplayRequired`
//! when the user explicitly enables `windows_keep_awake_on_battery` in Settings.
//! Subscribes to `PowerRegisterSuspendResumeNotification` for `PBT_APMSUSPEND` /
//! `PBT_APMRESUMEAUTOMATIC` events so active runs flush to SQLite WAL before forced lid-close
//! sleep and reconcile immediately on wake.

#![cfg(windows)]

use std::sync::atomic::{AtomicIsize, Ordering};
use std::sync::{Arc, Mutex, mpsc};
use std::thread::{self, JoinHandle};

use bistre_core::power::{PowerCoordinator, PowerGuardBackend, PowerLeasePolicy};
use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, SystemPowerEvent, lock_or_recover,
};
use tokio::sync::watch;
use windows_sys::Win32::Foundation::{
    CloseHandle, HANDLE, HWND, INVALID_HANDLE_VALUE, LPARAM, LRESULT, WPARAM,
};
use windows_sys::Win32::System::Power::{
    DEVICE_NOTIFY_SUBSCRIBE_PARAMETERS, GetSystemPowerStatus, HPOWERNOTIFY, PowerClearRequest,
    PowerCreateRequest, PowerRegisterSuspendResumeNotification, PowerRequestDisplayRequired,
    PowerRequestExecutionRequired, PowerRequestSystemRequired, PowerSetRequest,
    PowerUnregisterSuspendResumeNotification, SYSTEM_POWER_STATUS,
};
use windows_sys::Win32::System::Shutdown::{ShutdownBlockReasonCreate, ShutdownBlockReasonDestroy};
use windows_sys::Win32::System::SystemServices::POWER_REQUEST_CONTEXT_VERSION;
use windows_sys::Win32::System::Threading::{
    POWER_REQUEST_CONTEXT_SIMPLE_STRING, REASON_CONTEXT, REASON_CONTEXT_0,
};
use windows_sys::Win32::UI::WindowsAndMessaging::{
    CreateWindowExW, DEVICE_NOTIFY_CALLBACK, DefWindowProcW, DispatchMessageW, GWLP_USERDATA,
    GWLP_WNDPROC, GetMessageW, GetWindowLongPtrW, MSG, PBT_APMRESUMEAUTOMATIC,
    PBT_APMRESUMESUSPEND, PBT_APMSUSPEND, PostMessageW, PostQuitMessage, SetWindowLongPtrW,
    TranslateMessage, WM_CLOSE, WM_DESTROY, WM_ENDSESSION, WM_QUERYENDSESSION, WS_OVERLAPPED,
};

fn wide_utf16(s: &str) -> Vec<u16> {
    s.encode_utf16().chain(core::iter::once(0)).collect()
}

#[derive(Debug)]
struct ActiveHandle {
    raw: isize,
    display_held: bool,
}

impl Drop for ActiveHandle {
    #[expect(
        unsafe_code,
        reason = "Audited Win32 PowerClearRequest/CloseHandle FFI cleanup isolated to bistre-daemon."
    )]
    fn drop(&mut self) {
        let handle = self.raw as HANDLE;
        if handle.is_null() || handle == INVALID_HANDLE_VALUE {
            return;
        }
        // SAFETY: `handle` is a valid non-null power request handle owned exclusively by `self`.
        unsafe {
            for req in [PowerRequestSystemRequired, PowerRequestExecutionRequired] {
                if PowerClearRequest(handle, req) == 0 {
                    tracing::debug!("power request was not set");
                }
            }
            if self.display_held && PowerClearRequest(handle, PowerRequestDisplayRequired) == 0 {
                tracing::debug!("power request was not set");
            }
            if CloseHandle(handle) == 0 {
                tracing::debug!("power request handle close failed");
            }
        }
    }
}

/// Win32 power-request inhibitor registered into `bistre-core`'s `PowerCoordinator`.
#[derive(Debug, Default)]
pub(crate) struct Win32PowerGuard {
    active: Mutex<Option<ActiveHandle>>,
}

impl Win32PowerGuard {
    pub(crate) fn new() -> Arc<Self> {
        Arc::new(Self::default())
    }
}

impl Drop for Win32PowerGuard {
    fn drop(&mut self) {
        self.release();
    }
}

impl PowerGuardBackend for Win32PowerGuard {
    fn platform_name(&self) -> &'static str {
        "windows"
    }

    #[expect(
        unsafe_code,
        reason = "Audited Win32 PowerCreateRequest/PowerSetRequest FFI shim isolated to bistre-daemon."
    )]
    fn acquire(&self, policy: PowerLeasePolicy, reason: &str) -> BistreResult<bool> {
        self.release();
        if !policy.keep_awake_while_running {
            return Ok(false);
        }

        let mut wide_reason = wide_utf16(reason);
        let ctx = REASON_CONTEXT {
            Version: POWER_REQUEST_CONTEXT_VERSION,
            Flags: POWER_REQUEST_CONTEXT_SIMPLE_STRING,
            Reason: REASON_CONTEXT_0 {
                SimpleReasonString: wide_reason.as_mut_ptr(),
            },
        };

        // SAFETY: `ctx` points to a valid NUL-terminated UTF-16 string buffer `wide_reason`
        // that lives across the `PowerCreateRequest` call. Returned handle is owned by `ActiveHandle`
        // and freed deterministically on `release()` / `Drop`.
        let handle: HANDLE = unsafe { PowerCreateRequest(&raw const ctx) };
        if handle.is_null() || handle == INVALID_HANDLE_VALUE {
            return Err(BistreError::new(DiagnosticKey::PowerGuardDegraded));
        }

        // SAFETY: `handle` was just returned valid by `PowerCreateRequest`.
        let sys_ok = unsafe { PowerSetRequest(handle, PowerRequestSystemRequired) } != 0;
        // SAFETY: `handle` was just returned valid by `PowerCreateRequest`.
        let exec_ok = unsafe { PowerSetRequest(handle, PowerRequestExecutionRequired) } != 0;
        let display_held = policy.windows_keep_awake_on_battery && {
            // SAFETY: `handle` was just returned valid by `PowerCreateRequest`.
            unsafe { PowerSetRequest(handle, PowerRequestDisplayRequired) != 0 }
        };
        if !sys_ok && !exec_ok {
            // SAFETY: Close unused handle on total failure.
            if unsafe { CloseHandle(handle) } == 0 {
                tracing::debug!("power request handle close failed");
            }
            return Err(BistreError::new(DiagnosticKey::PowerGuardDegraded));
        }
        *lock_or_recover(&self.active, "active") = Some(ActiveHandle {
            raw: handle as isize,
            display_held,
        });
        Ok(true)
    }

    fn release(&self) {
        let taken = lock_or_recover(&self.active, "active").take();
        drop(taken);
    }

    #[expect(
        unsafe_code,
        reason = "Audited Win32 GetSystemPowerStatus read-only query isolated to bistre-daemon."
    )]
    fn is_on_ac_power(&self) -> bool {
        // SAFETY: `SYSTEM_POWER_STATUS` is a POD C struct valid when zero-initialized.
        let mut status: SYSTEM_POWER_STATUS = unsafe { core::mem::zeroed() };
        // SAFETY: `status` is a properly aligned stack struct populated by Win32.
        unsafe { GetSystemPowerStatus(&raw mut status) == 0 || status.ACLineStatus != 0 }
    }
}

/// RAII registration guard delivering Windows suspend/resume broadcasts to `PowerCoordinator`.
#[derive(Debug)]
pub(crate) struct Win32SuspendWatcher {
    reg_handle: isize,
    ctx_ptr: usize,
}

impl Win32SuspendWatcher {
    /// Registers a Win32 suspend/resume callback forwarding `PBT_APMSUSPEND` & `PBT_APMRESUME*`.
    #[expect(
        unsafe_code,
        reason = "Audited Win32 PowerRegisterSuspendResumeNotification callback isolated to bistre-daemon."
    )]
    pub(crate) fn register(coordinator: Arc<PowerCoordinator>) -> Option<Self> {
        let ctx_raw = Box::into_raw(Box::new(coordinator));
        let mut params = DEVICE_NOTIFY_SUBSCRIBE_PARAMETERS {
            Callback: Some(suspend_resume_callback),
            Context: ctx_raw.cast(),
        };
        let mut reg_handle: *mut core::ffi::c_void = core::ptr::null_mut();
        // SAFETY: `params.Context` stays live until `Win32SuspendWatcher::drop` unregisters it.
        let status = unsafe {
            PowerRegisterSuspendResumeNotification(
                DEVICE_NOTIFY_CALLBACK,
                (&raw mut params).cast(),
                &raw mut reg_handle,
            )
        };
        if status != 0 || reg_handle.is_null() {
            // SAFETY: Registration failed; reclaim `ctx_raw` now.
            unsafe { drop(Box::from_raw(ctx_raw)) };
            return None;
        }
        Some(Self {
            reg_handle: reg_handle as HPOWERNOTIFY,
            ctx_ptr: ctx_raw as usize,
        })
    }
}

impl Drop for Win32SuspendWatcher {
    #[expect(
        unsafe_code,
        reason = "Unregisters Win32 power callback before dropping its heap context."
    )]
    fn drop(&mut self) {
        // SAFETY: Unregister completes synchronously before we reclaim the context Box below.
        unsafe {
            if PowerUnregisterSuspendResumeNotification(self.reg_handle) != 0 {
                tracing::debug!("suspend/resume notification was already unregistered");
            }
            let ctx = self.ctx_ptr as *mut Arc<PowerCoordinator>;
            if !ctx.is_null() {
                drop(Box::from_raw(ctx));
            }
        }
    }
}

#[expect(
    unsafe_code,
    reason = "Extern system callback invoked by Windows Power Manager on suspend/resume."
)]
unsafe extern "system" fn suspend_resume_callback(
    context: *const core::ffi::c_void,
    event_type: u32,
    _setting: *const core::ffi::c_void,
) -> u32 {
    if context.is_null() {
        return 0;
    }
    if std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        // SAFETY: `context` is valid until `Win32SuspendWatcher::drop` unregisters the callback.
        let coord = unsafe { &*context.cast::<Arc<PowerCoordinator>>() };
        match event_type {
            PBT_APMSUSPEND => coord.notify_system_event(SystemPowerEvent::WillSuspend),
            PBT_APMRESUMEAUTOMATIC | PBT_APMRESUMESUSPEND => {
                coord.notify_system_event(SystemPowerEvent::DidResume);
            }
            _ => {}
        }
    }))
    .is_err()
    {
        tracing::error!("power_win32 suspend_resume_callback panicked");
    }
    0
}

/// Creates one named-pipe instance with the owner-only security descriptor.
#[expect(
    unsafe_code,
    reason = "Audited: tokio's raw security-attributes constructor (R29, ADR-0003)."
)]
pub(crate) fn create_owner_only_pipe(
    options: &tokio::net::windows::named_pipe::ServerOptions,
    endpoint: &str,
    security: &mut bistre_crypto::pipe_identity::OwnerOnlyPipeSecurity,
) -> BistreResult<tokio::net::windows::named_pipe::NamedPipeServer> {
    // SAFETY: `security` outlives this call; the kernel copies the descriptor.
    unsafe { options.create_with_security_attributes_raw(endpoint, security.as_raw_attributes()) }
        .map_err(|err| {
            tracing::warn!(raw_os_error = err.raw_os_error(), %err, "named pipe creation failed");
            BistreError::new(DiagnosticKey::DaemonUnavailable)
        })
}

/// Hidden top-level Win32 window receiving `WM_QUERYENDSESSION` / `WM_ENDSESSION` broadcasts
/// even when `bistre-daemon` runs detached/windowless (`A-081`).
#[derive(Debug)]
pub(crate) struct Win32SessionShutdownWatcher {
    hwnd: Arc<AtomicIsize>,
    thread: Option<JoinHandle<()>>,
}

struct SessionShutdownCtx {
    shutdown: Arc<watch::Sender<bool>>,
    urgent_budget: watch::Sender<Option<crate::ShutdownBudget>>,
    drain_done_rx: mpsc::Receiver<()>,
}

/// RAII guard registering `ShutdownBlockReasonCreate` during `WM_ENDSESSION` WAL draining and
/// clearing it via `ShutdownBlockReasonDestroy` on drop (even on timeout or panic).
struct ShutdownBlockReasonGuard(HWND);

impl ShutdownBlockReasonGuard {
    #[expect(
        unsafe_code,
        reason = "Audited Win32 ShutdownBlockReasonCreate during WM_ENDSESSION."
    )]
    fn create(hwnd: HWND, reason: &str) -> Self {
        let wide = wide_utf16(reason);
        // SAFETY: `hwnd` is this thread's live top-level window and `wide` is NUL-terminated UTF-16.
        if unsafe { ShutdownBlockReasonCreate(hwnd, wide.as_ptr()) } == 0 {
            tracing::debug!("ShutdownBlockReasonCreate returned 0");
        }
        Self(hwnd)
    }
}

impl Drop for ShutdownBlockReasonGuard {
    #[expect(
        unsafe_code,
        reason = "Audited Win32 ShutdownBlockReasonDestroy on drain exit."
    )]
    fn drop(&mut self) {
        // SAFETY: `self.0` is the live window registered in `ShutdownBlockReasonGuard::create`.
        if unsafe { ShutdownBlockReasonDestroy(self.0) } == 0 {
            tracing::debug!("ShutdownBlockReasonDestroy returned 0");
        }
    }
}

impl Win32SessionShutdownWatcher {
    pub(crate) fn spawn(
        shutdown: Arc<watch::Sender<bool>>,
        urgent_budget: watch::Sender<Option<crate::ShutdownBudget>>,
        drain_done_rx: mpsc::Receiver<()>,
    ) -> Option<Self> {
        let hwnd = Arc::new(AtomicIsize::new(0));
        let hwnd_bg = Arc::clone(&hwnd);
        let (ready_tx, ready_rx) = mpsc::sync_channel::<bool>(1);
        let ctx = SessionShutdownCtx {
            shutdown,
            urgent_budget,
            drain_done_rx,
        };
        let Ok(thread) = thread::Builder::new()
            .name("bistre-win32-session".to_owned())
            .spawn(move || run_hidden_window_loop(ctx, &hwnd_bg, &ready_tx))
        else {
            tracing::warn!("failed to spawn win32 session watcher thread");
            return None;
        };
        if !ready_rx.recv().unwrap_or(false) {
            if thread.join().is_err() {
                tracing::debug!("win32 session watcher thread panicked during init");
            }
            return None;
        }
        Some(Self {
            hwnd,
            thread: Some(thread),
        })
    }
}

impl Drop for Win32SessionShutdownWatcher {
    #[expect(
        unsafe_code,
        reason = "Audited Win32 PostMessageW(WM_CLOSE) to cleanly stop hidden shutdown window (A-081)."
    )]
    fn drop(&mut self) {
        let raw = self.hwnd.swap(0, Ordering::AcqRel);
        // SAFETY: `raw` is a live HWND created by `run_hidden_window_loop` before exit.
        if raw != 0 && unsafe { PostMessageW(raw as HWND, WM_CLOSE, 0, 0) } == 0 {
            tracing::debug!("hidden shutdown window already closed");
        }
        if let Some(handle) = self.thread.take()
            && handle.join().is_err()
        {
            tracing::debug!("win32 session watcher thread panicked on exit");
        }
    }
}

#[expect(
    unsafe_code,
    reason = "Audited hidden Win32 message loop for WM_QUERYENDSESSION/WM_ENDSESSION (A-081)."
)]
fn run_hidden_window_loop(
    ctx: SessionShutdownCtx,
    hwnd_slot: &AtomicIsize,
    ready_tx: &mpsc::SyncSender<bool>,
) {
    let class_name = wide_utf16("STATIC");
    let title = wide_utf16(&format!("BistreDaemonShutdown_{}", std::process::id()));
    let (null_h, null_p) = (core::ptr::null_mut(), core::ptr::null());
    // SAFETY: Creates a hidden top-level window (never `HWND_MESSAGE`, which skips WM_ENDSESSION).
    let hwnd = unsafe {
        CreateWindowExW(
            0,
            class_name.as_ptr(),
            title.as_ptr(),
            WS_OVERLAPPED,
            0,
            0,
            0,
            0,
            null_h,
            null_h,
            null_h,
            null_p,
        )
    };
    if hwnd.is_null() {
        if ready_tx.send(false).is_err() {
            tracing::debug!("session watcher caller dropped before hwnd creation failed");
        }
        return;
    }
    let ctx_raw = Box::into_raw(Box::new(ctx));
    let proc_ptr = session_wnd_proc as *const () as isize;
    // SAFETY: `hwnd` is owned by this thread; `ctx_raw` stays live until after the message loop ends
    // and `session_wnd_proc` matches the Win32 `WNDPROC` ABI.
    unsafe {
        SetWindowLongPtrW(hwnd, GWLP_USERDATA, ctx_raw as isize);
        SetWindowLongPtrW(hwnd, GWLP_WNDPROC, proc_ptr);
    }
    hwnd_slot.store(hwnd as isize, Ordering::Release);
    if ready_tx.send(true).is_err() {
        tracing::debug!("session watcher caller dropped before ready ack");
    }

    // SAFETY: Win32 `MSG` is a POD C struct valid when zero-initialized; standard message pump.
    unsafe {
        let mut msg: MSG = core::mem::zeroed();
        while GetMessageW(&raw mut msg, core::ptr::null_mut(), 0, 0) > 0 {
            TranslateMessage(&raw const msg);
            DispatchMessageW(&raw const msg);
        }
        hwnd_slot.store(0, Ordering::Release);
        SetWindowLongPtrW(hwnd, GWLP_USERDATA, 0);
        drop(Box::from_raw(ctx_raw));
    }
}

#[expect(
    unsafe_code,
    reason = "Extern Win32 WNDPROC handling WM_QUERYENDSESSION and WM_ENDSESSION (A-081)."
)]
unsafe extern "system" fn session_wnd_proc(
    hwnd: HWND,
    msg: u32,
    wparam: WPARAM,
    lparam: LPARAM,
) -> LRESULT {
    match msg {
        WM_QUERYENDSESSION => 1,
        WM_ENDSESSION => {
            if wparam != 0 {
                // SAFETY: `GWLP_USERDATA` stores `Box<SessionShutdownCtx>` valid for the window's life.
                let ptr =
                    unsafe { GetWindowLongPtrW(hwnd, GWLP_USERDATA) } as *const SessionShutdownCtx;
                if !ptr.is_null()
                    && std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                        // SAFETY: `ptr` points to the live `SessionShutdownCtx` in `GWLP_USERDATA`.
                        let ctx = unsafe { &*ptr };
                        let _block = ShutdownBlockReasonGuard::create(
                            hwnd,
                            "Flushing Bistre database checkpoint",
                        );
                        let budget = crate::ShutdownBudget::urgent_windows_session();
                        ctx.urgent_budget.send_replace(Some(budget));
                        ctx.shutdown.send_replace(true);
                        if let Err(err) = ctx.drain_done_rx.recv_timeout(budget.remaining()) {
                            tracing::warn!(?err, "windows endsession wal drain wait timed out");
                        }
                    }))
                    .is_err()
                {
                    tracing::error!("session_wnd_proc panicked while signaling shutdown");
                }
                // SAFETY: Exits the watcher message loop after signaling graceful daemon shutdown.
                unsafe { PostQuitMessage(0) };
            }
            0
        }
        WM_DESTROY => {
            // SAFETY: Ends `GetMessageW` loop cleanly when `WM_CLOSE` destroys the window.
            unsafe { PostQuitMessage(0) };
            0
        }
        // SAFETY: Forward unhandled messages to default Win32 window procedure.
        _ => unsafe { DefWindowProcW(hwnd, msg, wparam, lparam) },
    }
}
