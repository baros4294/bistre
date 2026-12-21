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
    DEVICE_NOTIFY_SUBSCRIBE_PARAMETERS, GetSystemPowerStatus, HPOWERNOTIFY, POWER_REQUEST_TYPE,
    PowerClearRequest, PowerCreateRequest, PowerRegisterSuspendResumeNotification,
    PowerRequestDisplayRequired, PowerRequestExecutionRequired, PowerRequestSystemRequired,
    PowerSetRequest, PowerUnregisterSuspendResumeNotification, SYSTEM_POWER_STATUS,
};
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
            clear_if_set(handle, PowerRequestSystemRequired);
            clear_if_set(handle, PowerRequestExecutionRequired);
            if self.display_held {
                clear_if_set(handle, PowerRequestDisplayRequired);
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

        let mut wide_reason: Vec<u16> = reason.encode_utf16().chain(core::iter::once(0)).collect();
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
        // SAFETY: `handle` is valid; ExecutionRequired prevents PLM process suspension on Modern Standby.
        let exec_ok = unsafe { PowerSetRequest(handle, PowerRequestExecutionRequired) } != 0;
        let display_held = if policy.windows_keep_awake_on_battery {
            // SAFETY: Opt-in battery override requested explicitly by user Settings toggle.
            let ok = unsafe { PowerSetRequest(handle, PowerRequestDisplayRequired) };
            ok != 0
        } else {
            false
        };

        if !sys_ok && !exec_ok {
            // SAFETY: Close unused handle on total failure.
            unsafe {
                if CloseHandle(handle) == 0 {
                    tracing::debug!("power request handle close failed");
                }
            }
            return Err(BistreError::new(DiagnosticKey::PowerGuardDegraded));
        }

        {
            let mut guard = lock_or_recover(&self.active, "active");
            *guard = Some(ActiveHandle {
                raw: handle as isize,
                display_held,
            });
        }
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
        let mut status = SYSTEM_POWER_STATUS {
            ACLineStatus: 255,
            BatteryFlag: 0,
            BatteryLifePercent: 255,
            SystemStatusFlag: 0,
            BatteryLifeTime: u32::MAX,
            BatteryFullLifeTime: u32::MAX,
        };
        // SAFETY: `status` is a properly aligned, stack-allocated `SYSTEM_POWER_STATUS` struct.
        let ok = unsafe { GetSystemPowerStatus(&raw mut status) };
        if ok == 0 {
            return true;
        }
        // `1` = Online (AC), `0` = Offline (DC battery), `255` = Unknown (desktop).
        status.ACLineStatus != 0
    }
}

#[expect(
    unsafe_code,
    reason = "Helper invoking Win32 PowerClearRequest on an owned handle."
)]
unsafe fn clear_if_set(handle: HANDLE, req: POWER_REQUEST_TYPE) {
    // SAFETY: Caller guarantees `handle` is a live handle returned by `PowerCreateRequest`.
    unsafe {
        if PowerClearRequest(handle, req) == 0 {
            tracing::debug!("power request was not set");
        }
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
        let boxed = Box::new(coordinator);
        let ctx_raw = Box::into_raw(boxed);
        let mut params = DEVICE_NOTIFY_SUBSCRIBE_PARAMETERS {
            Callback: Some(suspend_resume_callback),
            Context: ctx_raw.cast(),
        };
        let mut reg_handle: *mut core::ffi::c_void = core::ptr::null_mut();

        // SAFETY: `params.Context` points to `ctx_raw` which remains heap-allocated until
        // `Win32SuspendWatcher::drop` unregisters the callback first and then reclaims the Box.
        let status = unsafe {
            PowerRegisterSuspendResumeNotification(
                DEVICE_NOTIFY_CALLBACK,
                (&raw mut params).cast(),
                &raw mut reg_handle,
            )
        };
        if status != 0 || reg_handle.is_null() {
            // SAFETY: Registration failed, so Windows will never invoke the callback; reclaim now.
            unsafe {
                drop(Box::from_raw(ctx_raw));
            }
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
        let handle: HPOWERNOTIFY = self.reg_handle;
        // SAFETY: Unregister completes synchronously before we reclaim the context Box below.
        unsafe {
            if PowerUnregisterSuspendResumeNotification(handle) != 0 {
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
        // SAFETY: `context` is the valid `Box<Arc<PowerCoordinator>>` allocated in `register` and
        // kept alive strictly until `PowerUnregisterSuspendResumeNotification` finishes.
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
    // SAFETY: `as_raw_attributes` returns a valid SECURITY_ATTRIBUTES pointer whose descriptor
    // lives as long as `security`, which outlives this call; the kernel copies it.
    unsafe { options.create_with_security_attributes_raw(endpoint, security.as_raw_attributes()) }
        .map_err(|err| {
            tracing::warn!(
                raw_os_error = err.raw_os_error(),
                error = %err,
                "named pipe instance creation failed"
            );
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
    drain_done_rx: mpsc::Receiver<()>,
}

impl Win32SessionShutdownWatcher {
    pub(crate) fn spawn(
        shutdown: Arc<watch::Sender<bool>>,
        drain_done_rx: mpsc::Receiver<()>,
    ) -> Option<Self> {
        let hwnd = Arc::new(AtomicIsize::new(0));
        let hwnd_bg = Arc::clone(&hwnd);
        let (ready_tx, ready_rx) = mpsc::sync_channel::<bool>(1);
        let ctx = SessionShutdownCtx {
            shutdown,
            drain_done_rx,
        };
        let thread = match thread::Builder::new()
            .name("bistre-win32-session".to_owned())
            .spawn(move || run_hidden_window_loop(ctx, &hwnd_bg, &ready_tx))
        {
            Ok(handle) => handle,
            Err(err) => {
                tracing::warn!(error = %err, "failed to spawn win32 session watcher thread");
                return None;
            }
        };
        let started = ready_rx.recv().unwrap_or(false);
        if !started {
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
        if raw != 0 {
            // SAFETY: `raw` is a live HWND created by `run_hidden_window_loop` before exit.
            unsafe {
                if PostMessageW(raw as HWND, WM_CLOSE, 0, 0) == 0 {
                    tracing::debug!("hidden shutdown window already closed");
                }
            }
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
    let class_name: Vec<u16> = "STATIC".encode_utf16().chain(core::iter::once(0)).collect();
    let title: Vec<u16> = format!("BistreDaemonShutdown_{}", std::process::id())
        .encode_utf16()
        .chain(core::iter::once(0))
        .collect();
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
            core::ptr::null_mut(),
            core::ptr::null_mut(),
            core::ptr::null_mut(),
            core::ptr::null(),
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

    // SAFETY: Win32 `MSG` is a POD C struct valid when zero-initialized.
    let mut msg: MSG = unsafe { core::mem::zeroed() };
    // SAFETY: Standard Win32 message pump for this thread's hidden window.
    while unsafe { GetMessageW(&raw mut msg, core::ptr::null_mut(), 0, 0) } > 0 {
        // SAFETY: `msg` was just populated by `GetMessageW`.
        unsafe {
            TranslateMessage(&raw const msg);
            DispatchMessageW(&raw const msg);
        }
    }
    hwnd_slot.store(0, Ordering::Release);
    // SAFETY: Message loop exited (`WM_DESTROY` completed); reclaim the heap context once.
    unsafe {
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
                // SAFETY: `GWLP_USERDATA` stores the `Box<SessionShutdownCtx>` valid for the window's life.
                let ptr =
                    unsafe { GetWindowLongPtrW(hwnd, GWLP_USERDATA) } as *const SessionShutdownCtx;
                if !ptr.is_null()
                    && std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                        // SAFETY: `ptr` points to the live `SessionShutdownCtx` stored in `GWLP_USERDATA`.
                        let ctx = unsafe { &*ptr };
                        if ctx.shutdown.send(true).is_err() {
                            tracing::debug!("shutdown receiver already dropped");
                        }
                        // R2-E10: wait for bounded WAL drain before returning 0 to Windows.
                        if let Err(err) = ctx
                            .drain_done_rx
                            .recv_timeout(std::time::Duration::from_secs(4))
                        {
                            tracing::warn!(
                                ?err,
                                "windows endsession wal drain wait did not complete before deadline"
                            );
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
