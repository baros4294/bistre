//! Audited OS child-process containment shims (`ADR-0010`, Spec 04).

#[cfg(unix)]
pub use crate::unix_guard::UnixProcessGroupGuard;
#[cfg(windows)]
pub use crate::windows_child::SpawnedWindowsChild;

#[cfg(windows)]
use crate::windows_child::OwnedWinHandle;
#[cfg(windows)]
use std::os::windows::{io::FromRawHandle, process::ExitStatusExt};
#[cfg(windows)]
use windows_sys::Win32::{
    Foundation as win_fd,
    Security::SECURITY_ATTRIBUTES,
    Storage::FileSystem as win_fs,
    System::{JobObjects as win_job, Pipes::CreatePipe, Threading as win_th},
};

/// Exit code reported by processes killed through [`KillOnCloseJob::terminate`].
#[cfg(windows)]
pub const JOB_TERMINATED_EXIT_CODE: u32 = 1;

#[cfg(windows)]
#[expect(
    unsafe_code,
    reason = "Audited Win32 CloseHandle for owned containment handles."
)]
pub(crate) fn close_win_handle(raw: usize) {
    // SAFETY: `raw` is a valid non-null owned Win32 handle closed once here.
    let closed = unsafe { win_fd::CloseHandle(raw as win_fd::HANDLE) };
    debug_assert_ne!(closed, 0, "CloseHandle failed for owned containment handle");
}

#[cfg(windows)]
#[expect(
    unsafe_code,
    reason = "Audited Win32 WaitForSingleObject/GetExitCodeProcess for child reap."
)]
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

#[cfg(windows)]
#[expect(
    unsafe_code,
    reason = "Audited Win32 TerminateProcess on owned child process handle."
)]
pub(crate) fn terminate_win_process(raw: usize) -> std::io::Result<()> {
    // SAFETY: `raw` is a live process handle owned by `SpawnedWindowsChild`.
    if unsafe { win_th::TerminateProcess(raw as win_fd::HANDLE, JOB_TERMINATED_EXIT_CODE) } == 0 {
        return Err(std::io::Error::last_os_error());
    }
    Ok(())
}

#[cfg(windows)]
#[expect(
    unsafe_code,
    reason = "Audited Win32 CreateFileW(NUL) / CreatePipe / SetHandleInformation for child stdio."
)]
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

/// Spawns `cmd` suspended via `CreateProcessW`, assigns `hProcess` to `job`, and resumes
/// `hThread` directly via `ResumeThread` (no thread-snapshot scans).
#[cfg(windows)]
#[expect(
    unsafe_code,
    reason = "Audited Win32 CreateProcessW(CREATE_SUSPENDED) + AssignProcessToJobObject + ResumeThread."
)]
pub fn spawn_contained_windows_process(
    cmd: &std::process::Command,
    stdio: [bool; 3],
    creation_flags: u32,
    job: Option<&KillOnCloseJob>,
) -> std::io::Result<(SpawnedWindowsChild, bool)> {
    let (mut cmdline, env_block, cwd_wide) = crate::daemon_env::build_command_spawn_inputs(cmd)?;
    let (child_in, parent_in) = prepare_win_stdio(stdio[0], false)?;
    let (child_out, parent_out) = prepare_win_stdio(stdio[1], true)?;
    let (child_err, parent_err) = prepare_win_stdio(stdio[2], true)?;
    // SAFETY: zeroed STARTUPINFOW and PROCESS_INFORMATION are valid POD structs.
    let (mut si, mut pi): (win_th::STARTUPINFOW, win_th::PROCESS_INFORMATION) =
        unsafe { (core::mem::zeroed(), core::mem::zeroed()) };
    si.cb = u32::try_from(size_of::<win_th::STARTUPINFOW>()).unwrap_or(0);
    si.dwFlags = win_th::STARTF_USESTDHANDLES;
    (si.hStdInput, si.hStdOutput, si.hStdError) = (
        child_in.0 as win_fd::HANDLE,
        child_out.0 as win_fd::HANDLE,
        child_err.0 as win_fd::HANDLE,
    );
    let flags = creation_flags | win_th::CREATE_SUSPENDED | win_th::CREATE_UNICODE_ENVIRONMENT;
    let cwd_ptr = cwd_wide.as_ref().map_or(core::ptr::null(), Vec::as_ptr);
    // SAFETY: buffers and stdio handles live across the `CreateProcessW` call.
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
            &raw const si,
            &raw mut pi,
        )
    };
    drop((child_in, child_out, child_err));
    if ok == 0 {
        return Err(std::io::Error::last_os_error());
    }
    let process =
        OwnedWinHandle::new(pi.hProcess as usize).ok_or_else(std::io::Error::last_os_error)?;
    let thread =
        OwnedWinHandle::new(pi.hThread as usize).ok_or_else(std::io::Error::last_os_error)?;
    let assigned = job.is_some_and(|j| j.assign(process.0));
    // SAFETY: `thread` is the primary thread handle returned by `CreateProcessW(CREATE_SUSPENDED)`.
    let resumed = unsafe { win_th::ResumeThread(thread.0 as win_fd::HANDLE) };
    drop(thread);
    if resumed == u32::MAX {
        let err = std::io::Error::last_os_error();
        if assigned && let Some(active_job) = job {
            let _terminated = active_job.terminate();
        }
        let _killed = terminate_win_process(process.0);
        return Err(err);
    }
    Ok((
        SpawnedWindowsChild::new(process, pi.dwProcessId, parent_in, parent_out, parent_err),
        assigned,
    ))
}

/// An owned anonymous Win32 Job Object whose members die when it is terminated or dropped.
#[cfg(windows)]
#[derive(Debug)]
pub struct KillOnCloseJob {
    handle: usize,
}

#[cfg(windows)]
#[expect(unsafe_code, reason = "Audited Win32 SetInformationJobObject helper.")]
fn set_job_info<T>(raw: win_fd::HANDLE, class: win_job::JOBOBJECTINFOCLASS, val: &T) -> bool {
    let len = u32::try_from(size_of::<T>()).unwrap_or(0);
    // SAFETY: `raw` is a live job handle and `val` matches `class`.
    unsafe { win_job::SetInformationJobObject(raw, class, (&raw const *val).cast(), len) != 0 }
}

#[cfg(windows)]
#[expect(
    unsafe_code,
    reason = "Audited Win32 Job Object FFI for KILL_ON_JOB_CLOSE child containment (ADR-0010)."
)]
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
    fn limit_flags(&self) -> Option<u32> {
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

#[cfg(windows)]
impl Drop for KillOnCloseJob {
    fn drop(&mut self) {
        close_win_handle(self.handle);
    }
}

/// Installs `PR_SET_PDEATHSIG(SIGKILL)` on `cmd` on Linux/Android (`R2-E1`).
#[cfg(any(target_os = "linux", target_os = "android"))]
#[expect(
    unsafe_code,
    reason = "Audited pre_exec hook calling async-signal-safe prctl/getppid (ADR-0010)."
)]
pub fn kill_with_parent(cmd: &mut std::process::Command) {
    use std::os::unix::process::CommandExt;
    let Ok(parent) = libc::pid_t::try_from(std::process::id()) else {
        return;
    };
    // SAFETY: hook runs post-fork before exec and only calls async-signal-safe prctl/getppid.
    unsafe {
        cmd.pre_exec(move || {
            if libc::prctl(libc::PR_SET_PDEATHSIG, libc::SIGKILL) != 0 {
                return Err(std::io::Error::last_os_error());
            }
            if libc::getppid() != parent {
                return Err(std::io::Error::from_raw_os_error(libc::ESRCH));
            }
            Ok(())
        });
    }
}

/// Sends `SIGKILL` to the Unix process group `pgid` (created via `process_group(0)`).
#[cfg(unix)]
#[expect(
    unsafe_code,
    reason = "Audited POSIX kill(-pgid, SIGKILL) for process-group containment (ADR-0010)."
)]
pub fn kill_process_group(pgid: u32) -> bool {
    // SAFETY: `g > 1`, so `-g` targets only the child's own process group.
    matches!(libc::pid_t::try_from(pgid), Ok(g) if g > 1 && unsafe { libc::kill(-g, libc::SIGKILL) == 0 })
}

/// Opens a non-blocking Linux `pidfd` for `pid` when the kernel supports `pidfd_open(2)`.
#[cfg(target_os = "linux")]
#[expect(
    unsafe_code,
    reason = "Audited Linux SYS_pidfd_open syscall wrapped immediately in OwnedFd."
)]
pub(crate) fn try_open_pidfd(pid: u32) -> Option<std::os::fd::OwnedFd> {
    use std::os::fd::FromRawFd;
    let Ok(raw_pid) = libc::pid_t::try_from(pid) else {
        return None;
    };
    if raw_pid <= 1 {
        return None;
    }
    // SAFETY: `SYS_pidfd_open` takes `(pid_t, unsigned int)` and returns a new fd or -1.
    let raw_fd = unsafe { libc::syscall(libc::SYS_pidfd_open, raw_pid, libc::PIDFD_NONBLOCK) };
    match libc::c_int::try_from(raw_fd) {
        // SAFETY: `fd` is a freshly allocated valid file descriptor owned exclusively here.
        Ok(fd) if fd >= 0 => Some(unsafe { std::os::fd::OwnedFd::from_raw_fd(fd) }),
        _ => None,
    }
}

/// Launches `bistre-daemon --active-scoped --data-dir <data_dir>` fully detached on Windows.
#[cfg(windows)]
#[expect(
    unsafe_code,
    reason = "Audited Win32 CreateProcessW detached daemon launch (ADR-0003)."
)]
pub fn spawn_detached_daemon(
    exe: &std::path::Path,
    data_dir: &std::path::Path,
) -> std::io::Result<()> {
    let (app_wide, cmdline, env_block) =
        crate::daemon_env::build_windows_daemon_inputs(exe, data_dir)?;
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
            close_win_handle(pi.hProcess as usize);
            return Ok(());
        }
    }
    Err(std::io::Error::last_os_error())
}

/// Launches `bistre-daemon --active-scoped --data-dir <data_dir>` detached on Unix desktop.
#[cfg(all(unix, not(target_os = "android")))]
#[expect(
    unsafe_code,
    reason = "Audited POSIX posix_spawn detached daemon launch (ADR-0003)."
)]
pub fn spawn_detached_daemon(
    exe: &std::path::Path,
    data_dir: &std::path::Path,
) -> std::io::Result<()> {
    let (argv_strs, dev_null) = crate::daemon_env::build_unix_detached_argv(exe, data_dir)?;
    let env_strs = crate::daemon_env::build_unix_daemon_env();
    let (mut argv, mut envp) = (
        crate::daemon_env::cstr_ptrs(&argv_strs),
        crate::daemon_env::cstr_ptrs(&env_strs),
    );
    // SAFETY: `actions` and `attr` are initialized via POSIX init functions and destroyed right after `posix_spawn`.
    unsafe {
        let mut actions: libc::posix_spawn_file_actions_t = core::mem::zeroed();
        if libc::posix_spawn_file_actions_init(&raw mut actions) != 0 {
            return Err(std::io::Error::last_os_error());
        }
        let mut attr: libc::posix_spawnattr_t = core::mem::zeroed();
        if libc::posix_spawnattr_init(&raw mut attr) != 0 {
            debug_assert_eq!(libc::posix_spawn_file_actions_destroy(&raw mut actions), 0);
            return Err(std::io::Error::last_os_error());
        }
        for (fd, mode) in [
            (0, libc::O_RDONLY),
            (1, libc::O_WRONLY),
            (2, libc::O_WRONLY),
        ] {
            debug_assert_eq!(
                libc::posix_spawn_file_actions_addopen(
                    &raw mut actions,
                    fd,
                    dev_null.as_ptr(),
                    mode,
                    0
                ),
                0
            );
        }
        let pgroup_flag = i16::try_from(libc::POSIX_SPAWN_SETPGROUP).unwrap_or(0);
        debug_assert_eq!(
            libc::posix_spawnattr_setflags(&raw mut attr, pgroup_flag),
            0
        );
        debug_assert_eq!(libc::posix_spawnattr_setpgroup(&raw mut attr, 0), 0);
        let mut pid: libc::pid_t = 0;
        let path_ptr = argv_strs.first().map_or(core::ptr::null(), |s| s.as_ptr());
        let rc = libc::posix_spawn(
            &raw mut pid,
            path_ptr,
            &raw const actions,
            &raw const attr,
            argv.as_mut_ptr(),
            envp.as_mut_ptr(),
        );
        debug_assert_eq!(libc::posix_spawn_file_actions_destroy(&raw mut actions), 0);
        debug_assert_eq!(libc::posix_spawnattr_destroy(&raw mut attr), 0);
        if rc != 0 {
            return Err(std::io::Error::from_raw_os_error(rc));
        }
        if let Err(err) = std::thread::Builder::new()
            .name("bistre-daemon-reaper".to_owned())
            .spawn(move || {
                let mut status: libc::c_int = 0;
                debug_assert!(
                    matches!(libc::waitpid(pid, &raw mut status, 0), r if r == pid || r == -1)
                );
            })
        {
            debug_assert_ne!(err.kind(), std::io::ErrorKind::InvalidInput);
        }
    }
    Ok(())
}

#[cfg(not(any(windows, all(unix, not(target_os = "android")))))]
pub fn spawn_detached_daemon(
    _exe: &std::path::Path,
    _data_dir: &std::path::Path,
) -> std::io::Result<()> {
    Err(std::io::Error::new(
        std::io::ErrorKind::Unsupported,
        "detached daemon unsupported on this platform",
    ))
}

#[cfg(test)]
#[path = "containment_tests.rs"]
mod tests;
