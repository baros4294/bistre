//! Pure-safe Windows child process handle wrapper backed by audited FFI shims in `containment`.

use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, Ordering};

#[derive(Debug)]
pub(crate) struct OwnedWinHandle(pub(crate) usize);

impl OwnedWinHandle {
    pub(crate) fn new(raw: usize) -> Option<Self> {
        (raw != 0 && raw != usize::MAX).then_some(Self(raw))
    }

    pub(crate) fn into_raw(self) -> usize {
        core::mem::ManuallyDrop::new(self).0
    }
}

impl Drop for OwnedWinHandle {
    fn drop(&mut self) {
        crate::containment::close_win_handle(self.0);
    }
}

/// Owned Windows child spawned suspended via `CreateProcessW`, assigned to a Job Object,
/// and resumed directly via `ResumeThread(hThread)`.
#[derive(Debug)]
pub struct SpawnedWindowsChild {
    process: OwnedWinHandle,
    pid: u32,
    exited: AtomicBool,
    cached_status: Mutex<Option<std::process::ExitStatus>>,
    pub stdin: Option<std::fs::File>,
    pub stdout: Option<std::fs::File>,
    pub stderr: Option<std::fs::File>,
}

impl SpawnedWindowsChild {
    pub(crate) fn new(
        process: OwnedWinHandle,
        pid: u32,
        stdin: Option<std::fs::File>,
        stdout: Option<std::fs::File>,
        stderr: Option<std::fs::File>,
    ) -> Self {
        Self {
            process,
            pid,
            exited: AtomicBool::new(false),
            cached_status: Mutex::new(None),
            stdin,
            stdout,
            stderr,
        }
    }

    pub fn id(&self) -> Option<u32> {
        (!self.exited.load(Ordering::Acquire)).then_some(self.pid)
    }

    pub fn raw_handle(&self) -> Option<*mut core::ffi::c_void> {
        (!self.exited.load(Ordering::Acquire))
            .then(|| core::ptr::with_exposed_provenance_mut(self.process.0))
    }

    fn wait_cached(&self, timeout_ms: u32) -> std::io::Result<Option<std::process::ExitStatus>> {
        if let Some(status) = *bistre_protocol::lock_or_recover(&self.cached_status, "win_status") {
            return Ok(Some(status));
        }
        let res = crate::containment::wait_win_process(self.process.0, timeout_ms)?;
        if let Some(status) = res {
            self.exited.store(true, Ordering::Release);
            *bistre_protocol::lock_or_recover(&self.cached_status, "win_status") = Some(status);
        }
        Ok(res)
    }

    pub fn try_wait(&self) -> std::io::Result<Option<std::process::ExitStatus>> {
        self.wait_cached(0)
    }

    pub fn wait_blocking(&self) -> std::io::Result<std::process::ExitStatus> {
        self.wait_cached(u32::MAX)?
            .ok_or_else(|| std::io::Error::other("unexpected wait timeout"))
    }

    pub fn start_kill(&self) -> std::io::Result<()> {
        if self.exited.load(Ordering::Acquire) {
            return Ok(());
        }
        if let Err(err) = crate::containment::terminate_win_process(self.process.0) {
            return if self.try_wait()?.is_some() {
                Ok(())
            } else {
                Err(err)
            };
        }
        Ok(())
    }
}

impl Drop for SpawnedWindowsChild {
    fn drop(&mut self) {
        if !self.exited.load(Ordering::Acquire) {
            let _terminated = crate::containment::terminate_win_process(self.process.0);
        }
    }
}
