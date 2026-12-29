//! Hidden top-level Win32 window receiving `WM_QUERYENDSESSION` and `WM_ENDSESSION`
//! so the daemon can flush WAL checkpoints before Windows session logoff.

use std::sync::atomic::{AtomicIsize, Ordering};
use std::sync::{Arc, mpsc};
use std::thread::{self, JoinHandle};

use tokio::sync::watch;
use windows_sys::Win32::{
    Foundation as wf, System::Shutdown as ws, UI::WindowsAndMessaging as wui,
};

use super::{handle_endsession_signal, to_wide_nul};

/// Hidden top-level Win32 window receiving `WM_QUERYENDSESSION` / `WM_ENDSESSION`.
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

struct ShutdownBlockReasonGuard(wf::HWND);

#[expect(unsafe_code, reason = "Audited Win32 ShutdownBlockReasonCreate.")]
fn block_reason_guard(hwnd: wf::HWND) -> ShutdownBlockReasonGuard {
    let wide = to_wide_nul("Flushing Bistre database checkpoint");
    // SAFETY: `hwnd` is this thread's live window and `wide` is NUL-terminated UTF-16.
    if unsafe { ws::ShutdownBlockReasonCreate(hwnd, wide.as_ptr()) } == 0 {
        tracing::debug!("ShutdownBlockReasonCreate returned 0");
    }
    ShutdownBlockReasonGuard(hwnd)
}

impl Drop for ShutdownBlockReasonGuard {
    #[expect(unsafe_code, reason = "Audited Win32 ShutdownBlockReasonDestroy.")]
    fn drop(&mut self) {
        // SAFETY: `self.0` is the live window registered in `block_reason_guard`.
        if unsafe { ws::ShutdownBlockReasonDestroy(self.0) } == 0 {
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
            .inspect_err(|e| tracing::warn!(error = %e, "win32 session watcher spawn failed"))
        else {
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
    #[expect(unsafe_code, reason = "Audited Win32 WM_CLOSE FFI (A-081).")]
    fn drop(&mut self) {
        let raw = self.hwnd.swap(0, Ordering::AcqRel);
        if raw != 0 {
            // SAFETY: `raw` is a live HWND created by `run_hidden_window_loop` before exit.
            if unsafe { wui::PostMessageW(raw as wf::HWND, wui::WM_CLOSE, 0, 0) } == 0 {
                tracing::debug!("hidden shutdown window already closed");
            }
        }
        if let Some(h) = self.thread.take()
            && h.join().is_err()
        {
            tracing::debug!("win32 session watcher thread panicked on exit");
        }
    }
}

#[expect(unsafe_code, reason = "Audited Win32 message loop (A-081).")]
fn run_hidden_window_loop(
    ctx: SessionShutdownCtx,
    hwnd_slot: &AtomicIsize,
    ready_tx: &mpsc::SyncSender<bool>,
) {
    let cls = to_wide_nul("STATIC");
    let title = to_wide_nul(&format!("BistreDaemonShutdown_{}", std::process::id()));
    let (nh, np) = (core::ptr::null_mut(), core::ptr::null());
    let notify = |ok| {
        if ready_tx.send(ok).is_err() {
            tracing::debug!("session watcher caller dropped before ready ack");
        }
    };
    let (c, t, s) = (cls.as_ptr(), title.as_ptr(), wui::WS_OVERLAPPED);
    // SAFETY: Hidden top-level window (never `HWND_MESSAGE`, which skips WM_ENDSESSION).
    let hwnd = unsafe { wui::CreateWindowExW(0, c, t, s, 0, 0, 0, 0, nh, nh, nh, np) };
    if hwnd.is_null() {
        notify(false);
        return;
    }
    let (ctx_raw, wp) = (
        Box::into_raw(Box::new(ctx)),
        session_wnd_proc as *const () as isize,
    );
    // SAFETY: `hwnd` is owned by this thread; `ctx_raw` stays live until after loop exit.
    unsafe {
        wui::SetWindowLongPtrW(hwnd, wui::GWLP_USERDATA, ctx_raw as isize);
        wui::SetWindowLongPtrW(hwnd, wui::GWLP_WNDPROC, wp);
    }
    hwnd_slot.store(hwnd as isize, Ordering::Release);
    notify(true);
    // SAFETY: Win32 `MSG` is a POD struct valid when zeroed; standard message pump.
    unsafe {
        let mut msg: wui::MSG = core::mem::zeroed();
        loop {
            let rc = wui::GetMessageW(&raw mut msg, core::ptr::null_mut(), 0, 0);
            if rc <= 0 {
                if rc < 0 {
                    tracing::warn!("win32 session watcher GetMessageW returned -1");
                }
                break;
            }
            wui::TranslateMessage(&raw const msg);
            wui::DispatchMessageW(&raw const msg);
        }
        hwnd_slot.store(0, Ordering::Release);
        wui::SetWindowLongPtrW(hwnd, wui::GWLP_USERDATA, 0);
        drop(Box::from_raw(ctx_raw));
    }
}

#[expect(unsafe_code, reason = "Extern Win32 WNDPROC (A-081).")]
unsafe extern "system" fn session_wnd_proc(
    hwnd: wf::HWND,
    msg: u32,
    wparam: wf::WPARAM,
    lparam: wf::LPARAM,
) -> wf::LRESULT {
    match msg {
        wui::WM_QUERYENDSESSION => 1,
        wui::WM_ENDSESSION | wui::WM_DESTROY => {
            if msg == wui::WM_ENDSESSION && wparam != 0 {
                // SAFETY: `GWLP_USERDATA` holds `Box<SessionShutdownCtx>` for window lifetime.
                let ptr = unsafe { wui::GetWindowLongPtrW(hwnd, wui::GWLP_USERDATA) }
                    as *const SessionShutdownCtx;
                if !ptr.is_null()
                    && std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                        // SAFETY: `ptr` points to live `SessionShutdownCtx`.
                        let c = unsafe { &*ptr };
                        let _blk = block_reason_guard(hwnd);
                        let b = crate::ShutdownBudget::urgent_windows_session();
                        let _d = handle_endsession_signal(
                            &c.shutdown,
                            &c.urgent_budget,
                            &c.drain_done_rx,
                            b,
                        );
                    }))
                    .is_err()
                {
                    tracing::error!("session_wnd_proc panicked while signaling shutdown");
                }
            }
            if msg == wui::WM_DESTROY || wparam != 0 {
                // SAFETY: Exits watcher `GetMessageW` loop cleanly.
                unsafe { wui::PostQuitMessage(0) };
            }
            0
        }
        // SAFETY: Forward unhandled messages to default Win32 window procedure.
        _ => unsafe { wui::DefWindowProcW(hwnd, msg, wparam, lparam) },
    }
}
