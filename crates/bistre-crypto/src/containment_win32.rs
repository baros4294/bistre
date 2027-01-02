//! Audited Win32 child-process containment and detached-daemon FFI shims (`ADR-0010`, Spec 04).

use std::os::windows::{io::FromRawHandle, process::ExitStatusExt};

use windows_sys::Win32::{
    Foundation as win_fd,
    Security::SECURITY_ATTRIBUTES,
    Storage::FileSystem as win_fs,
    System::{JobObjects as win_job, Pipes::CreatePipe, Threading as win_th},
};

use crate::windows_child_win32::{OwnedWinHandle, SpawnedWindowsChild};

/// Exit code reported by processes killed through [`KillOnCloseJob::terminate`].
pub const JOB_TERMINATED_EXIT_CODE: u32 = 1;

pub(crate) fn close_win_handle(raw: usize) {
    // SAFETY: `raw` is a valid non-null owned Win32 handle closed once here.
    let closed = unsafe { win_fd::CloseHandle(raw as win_fd::HANDLE) };
    debug_assert_ne!(closed, 0, "CloseHandle failed for owned containment handle");
}

pub(crate) fn wait_win_process(
    raw: usize,
    timeout_ms: u32,
) -> std::io::Result<Option<std::process::ExitStatus>> {
    let h = raw as win_fd::HANDLE;
    // SAFETY: `h` is a live process handle owned by `SpawnedWindowsChild`.
    let wait = unsafe { win_th::WaitForSingleObject(h, timeout_ms) };
    if wait == win_fd::WAIT_TIMEOUT {
        return Ok(None);
    }
    if wait != win_fd::WAIT_OBJECT_0 {
        return Err(std::io::Error::last_os_error());
    }
    let mut code = 0_u32;
    // SAFETY: `h` has signaled; `code` is a valid out-pointer.
    if unsafe { win_th::GetExitCodeProcess(h, &raw mut code) } == 0 {
        return Err(std::io::Error::last_os_error());
    }
    Ok(Some(std::process::ExitStatus::from_raw(code)))
}

pub(crate) fn terminate_win_process(raw: usize) -> std::io::Result<()> {
    // SAFETY: `raw` is a live process handle owned by `SpawnedWindowsChild`.
    if unsafe { win_th::TerminateProcess(raw as win_fd::HANDLE, JOB_TERMINATED_EXIT_CODE) } == 0 {
        return Err(std::io::Error::last_os_error());
    }
    Ok(())
}

fn prepare_win_stdio(
    piped: bool,
    for_child_write: bool,
) -> std::io::Result<(OwnedWinHandle, Option<std::fs::File>)> {
    let sa = SECURITY_ATTRIBUTES {
        nLength: u32::try_from(size_of::<SECURITY_ATTRIBUTES>()).unwrap_or(0),
        lpSecurityDescriptor: core::ptr::null_mut(),
        bInheritHandle: 1,
    };
    if !piped {
        let nul: Vec<u16> = "NUL\0".encode_utf16().collect();
        let access = if for_child_write {
            win_fs::FILE_GENERIC_WRITE
        } else {
            win_fs::FILE_GENERIC_READ
        };
        // SAFETY: `nul` is NUL-terminated UTF-16 and `sa` is valid across the call.
        let raw = unsafe {
            win_fs::CreateFileW(
                nul.as_ptr(),
                access,
                win_fs::FILE_SHARE_READ | win_fs::FILE_SHARE_WRITE,
                &raw const sa,
                win_fs::OPEN_EXISTING,
                0,
                core::ptr::null_mut(),
            )
        };
        let h = OwnedWinHandle::new(raw as usize).ok_or_else(std::io::Error::last_os_error)?;
        return Ok((h, None));
    }
    let (mut r, mut w) = (core::ptr::null_mut(), core::ptr::null_mut());
    // SAFETY: out-pointers and `sa` are valid across `CreatePipe`.
    if unsafe { CreatePipe(&raw mut r, &raw mut w, &raw const sa, 0) } == 0 {
        return Err(std::io::Error::last_os_error());
    }
    let read_h = OwnedWinHandle::new(r as usize).ok_or_else(std::io::Error::last_os_error)?;
    let write_h = OwnedWinHandle::new(w as usize).ok_or_else(std::io::Error::last_os_error)?;
    let (child_end, parent_end) = if for_child_write {
        (write_h, read_h)
    } else {
        (read_h, write_h)
    };
    let ph = parent_end.0 as win_fd::HANDLE;
    // SAFETY: mark parent end non-inheritable before spawning the child.
    if unsafe { win_fd::SetHandleInformation(ph, win_fd::HANDLE_FLAG_INHERIT, 0) } == 0 {
        return Err(std::io::Error::last_os_error());
    }
    // SAFETY: transfers ownership of the valid handle to `std::fs::File`.
    let file =
        unsafe { std::fs::File::from_raw_handle((parent_end.into_raw() as win_fd::HANDLE).cast()) };
    Ok((child_end, Some(file)))
}

/// RAII owner for a Win32 `PROC_THREAD_ATTRIBUTE_LIST` restricting handle inheritance strictly
/// to the child's stdio handles (`PROC_THREAD_ATTRIBUTE_HANDLE_LIST`).
struct ProcThreadHandleList {
    // Kept alive as heap-pinned backing storage while the attribute list references it.
    _buf: Box<[usize]>,
    list: win_th::LPPROC_THREAD_ATTRIBUTE_LIST,
}

impl ProcThreadHandleList {
    fn new(handles: &mut [win_fd::HANDLE; 3]) -> std::io::Result<Self> {
        let mut bytes_needed: usize = 0;
        // SAFETY: Querying required size for a 1-attribute list returns `0` with `ERROR_INSUFFICIENT_BUFFER`.
        let _size_probe = unsafe {
            win_th::InitializeProcThreadAttributeList(
                core::ptr::null_mut(),
                1,
                0,
                &raw mut bytes_needed,
            )
        };
        if bytes_needed == 0 {
            return Err(std::io::Error::last_os_error());
        }
        let words = bytes_needed.div_ceil(size_of::<usize>());
        let mut buf = vec![0_usize; words].into_boxed_slice();
        let list =
            buf.as_mut_ptr().cast::<core::ffi::c_void>() as win_th::LPPROC_THREAD_ATTRIBUTE_LIST;
        // SAFETY: `buf` is aligned to `usize` and has at least `bytes_needed` bytes.
        if unsafe { win_th::InitializeProcThreadAttributeList(list, 1, 0, &raw mut bytes_needed) }
            == 0
        {
            return Err(std::io::Error::last_os_error());
        }
        let guard = Self { _buf: buf, list };
        // SAFETY: `handles` remains alive across `CreateProcessW` in the caller stack frame.
        let ok = unsafe {
            win_th::UpdateProcThreadAttribute(
                guard.list,
                0,
                usize::try_from(win_th::PROC_THREAD_ATTRIBUTE_HANDLE_LIST).unwrap_or(0x0002_0002),
                handles.as_mut_ptr().cast(),
                size_of::<[win_fd::HANDLE; 3]>(),
                core::ptr::null_mut(),
                core::ptr::null(),
            )
        };
        if ok == 0 {
            return Err(std::io::Error::last_os_error());
        }
        Ok(guard)
    }
}

impl Drop for ProcThreadHandleList {
    fn drop(&mut self) {
        // SAFETY: `self.list` was initialized by `InitializeProcThreadAttributeList`.
        unsafe {
            win_th::DeleteProcThreadAttributeList(self.list);
        }
    }
}

/// Spawns `cmd` suspended via `CreateProcessW` with `PROC_THREAD_ATTRIBUTE_HANDLE_LIST`
/// (limiting inheritance strictly to stdio handles), assigns `hProcess` to `job`, and resumes
/// `hThread` directly via `ResumeThread`. Terminates without resuming if job assignment fails.
pub fn spawn_contained_windows_process(
    cmd: &std::process::Command,
    stdio: [bool; 3],
    creation_flags: u32,
    job: &KillOnCloseJob,
) -> std::io::Result<SpawnedWindowsChild> {
    let (mut cmdline, env_block, cwd_wide) =
        crate::daemon_env_win32::build_command_spawn_inputs(cmd)?;
    let (child_in, parent_in) = prepare_win_stdio(stdio[0], false)?;
    let (child_out, parent_out) = prepare_win_stdio(stdio[1], true)?;
    let (child_err, parent_err) = prepare_win_stdio(stdio[2], true)?;
    let mut inherit_handles = [
        child_in.0 as win_fd::HANDLE,
        child_out.0 as win_fd::HANDLE,
        child_err.0 as win_fd::HANDLE,
    ];
    let attr_list = ProcThreadHandleList::new(&mut inherit_handles)?;
    // SAFETY: zeroed STARTUPINFOEXW and PROCESS_INFORMATION are valid POD structs.
    let (mut si_ex, mut pi): (win_th::STARTUPINFOEXW, win_th::PROCESS_INFORMATION) =
        unsafe { (core::mem::zeroed(), core::mem::zeroed()) };
    si_ex.StartupInfo.cb = u32::try_from(size_of::<win_th::STARTUPINFOEXW>()).unwrap_or(0);
    si_ex.StartupInfo.dwFlags = win_th::STARTF_USESTDHANDLES;
    (
        si_ex.StartupInfo.hStdInput,
        si_ex.StartupInfo.hStdOutput,
        si_ex.StartupInfo.hStdError,
    ) = (inherit_handles[0], inherit_handles[1], inherit_handles[2]);
    si_ex.lpAttributeList = attr_list.list;
    let flags = creation_flags
        | win_th::CREATE_SUSPENDED
        | win_th::CREATE_UNICODE_ENVIRONMENT
        | win_th::EXTENDED_STARTUPINFO_PRESENT;
    let cwd_ptr = cwd_wide.as_ref().map_or(core::ptr::null(), Vec::as_ptr);
    // SAFETY: buffers, `inherit_handles`, `attr_list`, and stdio handles live across `CreateProcessW`.
    let ok = unsafe {
        win_th::CreateProcessW(
            core::ptr::null(),
            cmdline.as_mut_ptr(),
            core::ptr::null(),
            core::ptr::null(),
            1,
            flags,
            env_block.as_ptr().cast(),
            cwd_ptr,
            (&raw const si_ex).cast::<win_th::STARTUPINFOW>(),
            &raw mut pi,
        )
    };
    drop(attr_list);
    drop((child_in, child_out, child_err));
    if ok == 0 {
        return Err(std::io::Error::last_os_error());
    }
    let process =
        OwnedWinHandle::new(pi.hProcess as usize).ok_or_else(std::io::Error::last_os_error)?;
    let thread =
        OwnedWinHandle::new(pi.hThread as usize).ok_or_else(std::io::Error::last_os_error)?;
    if !job.assign(process.0) {
        let err = std::io::Error::last_os_error();
        let _killed = terminate_win_process(process.0);
        drop(thread);
        return Err(err);
    }
    // SAFETY: `thread` is the primary thread handle returned by `CreateProcessW(CREATE_SUSPENDED)`.
    let resumed = unsafe { win_th::ResumeThread(thread.0 as win_fd::HANDLE) };
    drop(thread);
    if resumed == u32::MAX {
        let err = std::io::Error::last_os_error();
        let _terminated = job.terminate();
        let _killed = terminate_win_process(process.0);
        return Err(err);
    }
    Ok(SpawnedWindowsChild::new(
        process,
        pi.dwProcessId,
        parent_in,
        parent_out,
        parent_err,
    ))
}

/// An owned anonymous Win32 Job Object whose members die when it is terminated or dropped.
#[derive(Debug)]
pub struct KillOnCloseJob {
    handle: usize,
}

fn set_job_info<T>(raw: win_fd::HANDLE, class: win_job::JOBOBJECTINFOCLASS, val: &T) -> bool {
    let len = u32::try_from(size_of::<T>()).unwrap_or(0);
    // SAFETY: `raw` is a live job handle and `val` matches `class`.
    unsafe { win_job::SetInformationJobObject(raw, class, (&raw const *val).cast(), len) != 0 }
}

impl KillOnCloseJob {
    pub fn new() -> Option<Self> {
        Self::create_with_limits(None)
    }

    pub fn with_resource_limits(cpu_percent: u32, max_job_memory_bytes: usize) -> Option<Self> {
        Self::create_with_limits(Some((cpu_percent.clamp(1, 100), max_job_memory_bytes)))
    }

    fn create_with_limits(limits: Option<(u32, usize)>) -> Option<Self> {
        // SAFETY: null attributes and null name create an anonymous non-inheritable job.
        let raw = unsafe { win_job::CreateJobObjectW(core::ptr::null(), core::ptr::null()) };
        if raw.is_null() {
            return None;
        }
        let job = Self {
            handle: raw as usize,
        };
        // SAFETY: zeroed JOBOBJECT_EXTENDED_LIMIT_INFORMATION is a valid POD struct.
        let mut info: win_job::JOBOBJECT_EXTENDED_LIMIT_INFORMATION =
            unsafe { core::mem::zeroed() };
        info.BasicLimitInformation.LimitFlags = win_job::JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
            | win_job::JOB_OBJECT_LIMIT_DIE_ON_UNHANDLED_EXCEPTION;
        if let Some((_, max_mem)) = limits
            && max_mem > 0
        {
            info.BasicLimitInformation.LimitFlags |= win_job::JOB_OBJECT_LIMIT_JOB_MEMORY;
            info.JobMemoryLimit = max_mem;
        }
        if !set_job_info(raw, win_job::JobObjectExtendedLimitInformation, &info) {
            return None;
        }
        if let Some((cpu_pct, _)) = limits {
            let cpu = win_job::JOBOBJECT_CPU_RATE_CONTROL_INFORMATION {
                ControlFlags: win_job::JOB_OBJECT_CPU_RATE_CONTROL_ENABLE
                    | win_job::JOB_OBJECT_CPU_RATE_CONTROL_HARD_CAP,
                Anonymous: win_job::JOBOBJECT_CPU_RATE_CONTROL_INFORMATION_0 {
                    CpuRate: cpu_pct.saturating_mul(100),
                },
            };
            if !set_job_info(raw, win_job::JobObjectCpuRateControlInformation, &cpu) {
                return None;
            }
        }
        Some(job)
    }

    #[cfg(test)]
    pub(crate) fn with_active_process_limit(max_processes: u32) -> Option<Self> {
        let job = Self::new()?;
        // SAFETY: zeroed JOBOBJECT_EXTENDED_LIMIT_INFORMATION is a valid POD struct.
        let mut info: win_job::JOBOBJECT_EXTENDED_LIMIT_INFORMATION =
            unsafe { core::mem::zeroed() };
        info.BasicLimitInformation.LimitFlags = win_job::JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
            | win_job::JOB_OBJECT_LIMIT_DIE_ON_UNHANDLED_EXCEPTION
            | win_job::JOB_OBJECT_LIMIT_ACTIVE_PROCESS;
        info.BasicLimitInformation.ActiveProcessLimit = max_processes;
        set_job_info(job.raw(), win_job::JobObjectExtendedLimitInformation, &info).then_some(job)
    }

    #[cfg(test)]
    pub(crate) fn limit_flags(&self) -> Option<u32> {
        // SAFETY: zeroed struct is valid POD filled by the kernel.
        let mut info: win_job::JOBOBJECT_EXTENDED_LIMIT_INFORMATION =
            unsafe { core::mem::zeroed() };
        let len =
            u32::try_from(size_of::<win_job::JOBOBJECT_EXTENDED_LIMIT_INFORMATION>()).unwrap_or(0);
        let class = win_job::JobObjectExtendedLimitInformation;
        // SAFETY: live job handle and matching buffer size.
        let ok = unsafe {
            win_job::QueryInformationJobObject(
                self.raw(),
                class,
                (&raw mut info).cast(),
                len,
                core::ptr::null_mut(),
            )
        };
        (ok != 0).then_some(info.BasicLimitInformation.LimitFlags)
    }

    #[cfg(test)]
    pub(crate) fn handle_addr(&self) -> usize {
        self.handle
    }

    fn raw(&self) -> win_fd::HANDLE {
        self.handle as win_fd::HANDLE
    }

    pub fn assign(&self, addr: usize) -> bool {
        let h = core::ptr::with_exposed_provenance_mut(addr);
        // SAFETY: `self.raw()` is a live job handle and `h` is an open child process handle.
        addr != 0 && unsafe { win_job::AssignProcessToJobObject(self.raw(), h) != 0 }
    }

    pub fn contains(&self, addr: usize) -> bool {
        let h = core::ptr::with_exposed_provenance_mut(addr);
        let mut res: windows_sys::core::BOOL = 0;
        // SAFETY: both handles are live and `res` is a valid out-pointer.
        addr != 0
            && unsafe { win_job::IsProcessInJob(h, self.raw(), &raw mut res) != 0 && res != 0 }
    }

    pub fn terminate(&self) -> bool {
        // SAFETY: `self.raw()` is this guard's live job handle.
        unsafe { win_job::TerminateJobObject(self.raw(), JOB_TERMINATED_EXIT_CODE) != 0 }
    }
}

impl Drop for KillOnCloseJob {
    fn drop(&mut self) {
        close_win_handle(self.handle);
    }
}

/// Parent-side OS readiness channel for a detached Windows `bistre-daemon` launch.
#[derive(Debug)]
pub struct DaemonReadiness {
    ready_event: OwnedWinHandle,
    process: OwnedWinHandle,
}

impl DaemonReadiness {
    /// Synchronously waits up to `timeout` for the daemon to signal its named event or exit.
    pub fn wait_timeout(
        &self,
        timeout: std::time::Duration,
    ) -> crate::containment::DaemonReadinessOutcome {
        use crate::containment::DaemonReadinessOutcome;
        let handles = [
            self.ready_event.0 as win_fd::HANDLE,
            self.process.0 as win_fd::HANDLE,
        ];
        let ms = u32::try_from(timeout.as_millis()).unwrap_or(u32::MAX - 1);
        // SAFETY: both handles are live owned Win32 synchronization handles for the duration of the wait.
        let wait = unsafe { win_th::WaitForMultipleObjects(2, handles.as_ptr(), 0, ms) };
        if wait == win_fd::WAIT_OBJECT_0 {
            DaemonReadinessOutcome::Ready
        } else if wait == win_fd::WAIT_TIMEOUT {
            DaemonReadinessOutcome::TimedOut
        } else {
            DaemonReadinessOutcome::ExitedEarly
        }
    }
}

/// Child-side readiness notifier for Windows `bistre-daemon` (`--ready-event`).
#[derive(Debug, Default)]
pub struct DaemonReadyNotifier {
    event_name: Option<String>,
}

impl DaemonReadyNotifier {
    /// Wraps an optional `Local\bistre-ready-*` event name from CLI arguments.
    pub fn from_event_name(event_name: Option<String>) -> Self {
        Self { event_name }
    }

    /// Opens the parent-created manual-reset event and signals readiness.
    pub fn notify(&mut self) {
        let Some(name) = self.event_name.take() else {
            return;
        };
        let wide: Vec<u16> = name.encode_utf16().chain(core::iter::once(0)).collect();
        // SAFETY: `wide` is NUL-terminated UTF-16 and `EVENT_MODIFY_STATE` requests only SetEvent.
        let raw = unsafe { win_th::OpenEventW(win_th::EVENT_MODIFY_STATE, 0, wide.as_ptr()) };
        if let Some(handle) = OwnedWinHandle::new(raw as usize) {
            // SAFETY: `handle` is a live Win32 event opened with `EVENT_MODIFY_STATE`.
            let signaled = unsafe { win_th::SetEvent(handle.0 as win_fd::HANDLE) };
            debug_assert_ne!(signaled, 0);
        }
    }
}

fn create_windows_readiness_event() -> std::io::Result<(String, OwnedWinHandle)> {
    let mut nonce = [0_u8; 16];
    getrandom::fill(&mut nonce)
        .map_err(|err| std::io::Error::other(format!("readiness nonce failed: {err}")))?;
    let name = format!("Local\\bistre-ready-{}", hex::encode(nonce));
    let wide: Vec<u16> = name.encode_utf16().chain(core::iter::once(0)).collect();
    // SAFETY: manual-reset, non-signaled, non-inheritable event in current session namespace.
    let raw = unsafe { win_th::CreateEventW(core::ptr::null(), 1, 0, wide.as_ptr()) };
    let handle = OwnedWinHandle::new(raw as usize).ok_or_else(std::io::Error::last_os_error)?;
    Ok((name, handle))
}

fn spawn_detached_daemon_win32(
    exe: &std::path::Path,
    data_dir: &std::path::Path,
    ready_event: Option<&str>,
) -> std::io::Result<OwnedWinHandle> {
    let (app_wide, cmdline, env_block) =
        crate::daemon_env_win32::build_windows_daemon_inputs(exe, data_dir, ready_event)?;
    let base = win_th::CREATE_NO_WINDOW
        | win_th::CREATE_NEW_PROCESS_GROUP
        | win_th::CREATE_UNICODE_ENVIRONMENT;
    for flags in [base | win_th::CREATE_BREAKAWAY_FROM_JOB, base] {
        let mut cmd_buf = cmdline.clone();
        // SAFETY: zeroed STARTUPINFOW and PROCESS_INFORMATION are valid POD structs.
        let (mut si, mut pi): (win_th::STARTUPINFOW, win_th::PROCESS_INFORMATION) =
            unsafe { (core::mem::zeroed(), core::mem::zeroed()) };
        si.cb = u32::try_from(size_of::<win_th::STARTUPINFOW>()).unwrap_or(0);
        // SAFETY: UTF-16 buffers are NUL-terminated and live across `CreateProcessW`.
        let ok = unsafe {
            win_th::CreateProcessW(
                app_wide.as_ptr(),
                cmd_buf.as_mut_ptr(),
                core::ptr::null(),
                core::ptr::null(),
                0,
                flags,
                env_block.as_ptr().cast(),
                core::ptr::null(),
                &raw const si,
                &raw mut pi,
            )
        };
        if ok != 0 {
            close_win_handle(pi.hThread as usize);
            return OwnedWinHandle::new(pi.hProcess as usize)
                .ok_or_else(std::io::Error::last_os_error);
        }
    }
    Err(std::io::Error::last_os_error())
}

/// Launches `bistre-daemon --active-scoped --data-dir <data_dir>` fully detached on Windows.
pub fn spawn_detached_daemon(
    exe: &std::path::Path,
    data_dir: &std::path::Path,
) -> std::io::Result<()> {
    let process = spawn_detached_daemon_win32(exe, data_dir, None)?;
    drop(process);
    Ok(())
}

/// Launches `bistre-daemon` detached on Windows with a session-scoped readiness event.
pub fn spawn_detached_with_readiness(
    exe: &std::path::Path,
    data_dir: &std::path::Path,
) -> std::io::Result<DaemonReadiness> {
    let (name, ready_event) = create_windows_readiness_event()?;
    let process = spawn_detached_daemon_win32(exe, data_dir, Some(&name))?;
    Ok(DaemonReadiness {
        ready_event,
        process,
    })
}
