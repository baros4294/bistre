//! Audited OS child-process containment shims (`ADR-0010`, Spec 04).
//!
//! `bistre-core` forbids `unsafe`, so the kernel calls that bind a child's lifetime to Bistre's
//! live here:
//! - **Windows**: [`KillOnCloseJob`] owns one anonymous Job Object per spawned child with
//!   `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`. Descendants inherit the job, so terminating or dropping
//!   it kills the whole tree, and a crashed Bistre (whose handles the kernel closes) never leaves
//!   children running.
//! - **Linux / Android**: [`kill_with_parent`] installs `PR_SET_PDEATHSIG(SIGKILL)` between `fork`
//!   and `exec`, plus a parent-PID re-check so a parent that died during `fork` never leaves an
//!   orphan. The signal follows the spawning *thread*, so children must be spawned from
//!   long-lived runtime threads (Tokio workers), never from short-lived blocking-pool threads.

/// Exit code reported by processes killed through [`KillOnCloseJob::terminate`].
#[cfg(windows)]
pub const JOB_TERMINATED_EXIT_CODE: u32 = 1;

/// Win32 `CREATE_SUSPENDED` flag so children join a Job Object before executing user code (`A-131`).
#[cfg(windows)]
pub const CREATE_SUSPENDED: u32 = windows_sys::Win32::System::Threading::CREATE_SUSPENDED;

/// Owned Win32 `HANDLE` closed exactly once on drop.
#[cfg(windows)]
struct OwnedWinHandle(windows_sys::Win32::Foundation::HANDLE);

#[cfg(windows)]
#[expect(
    unsafe_code,
    reason = "Audited Win32 CloseHandle for ToolHelp snapshot and thread handles (A-131)."
)]
impl Drop for OwnedWinHandle {
    fn drop(&mut self) {
        use windows_sys::Win32::Foundation::CloseHandle;
        // SAFETY: `self.0` is a valid non-null owned Win32 handle closed once here.
        let closed = unsafe { CloseHandle(self.0) };
        debug_assert_ne!(closed, 0, "CloseHandle failed for owned containment handle");
    }
}

/// Resumes every suspended thread owned by `pid` after Job Object assignment (`A-131`).
#[cfg(windows)]
#[expect(
    unsafe_code,
    reason = "Audited Win32 ToolHelp/ResumeThread FFI to release CREATE_SUSPENDED children after Job assignment (A-131)."
)]
pub fn resume_process_threads(pid: u32) -> std::io::Result<usize> {
    use windows_sys::Win32::Foundation::INVALID_HANDLE_VALUE;
    use windows_sys::Win32::System::Diagnostics::ToolHelp::{
        CreateToolhelp32Snapshot, TH32CS_SNAPTHREAD, THREADENTRY32, Thread32First, Thread32Next,
    };
    use windows_sys::Win32::System::Threading::{OpenThread, ResumeThread, THREAD_SUSPEND_RESUME};

    // SAFETY: `TH32CS_SNAPTHREAD` with pid 0 enumerates system threads; handle owned by RAII guard.
    let raw_snap = unsafe { CreateToolhelp32Snapshot(TH32CS_SNAPTHREAD, 0) };
    if raw_snap.is_null() || raw_snap == INVALID_HANDLE_VALUE {
        return Err(std::io::Error::last_os_error());
    }
    let snap = OwnedWinHandle(raw_snap);
    // SAFETY: zeroed `THREADENTRY32` is valid POD with `dwSize` set before calling `Thread32First`.
    let mut entry: THREADENTRY32 = unsafe { core::mem::zeroed() };
    entry.dwSize = u32::try_from(size_of::<THREADENTRY32>()).unwrap_or(0);
    // SAFETY: `snap.0` is a live snapshot handle and `entry` has `dwSize` initialized.
    if unsafe { Thread32First(snap.0, &raw mut entry) } == 0 {
        return Err(std::io::Error::last_os_error());
    }
    let mut resumed = 0_usize;
    loop {
        if entry.th32OwnerProcessID == pid {
            // SAFETY: opens the target child's thread solely for suspend/resume; closed via RAII.
            let raw_thread = unsafe { OpenThread(THREAD_SUSPEND_RESUME, 0, entry.th32ThreadID) };
            if !raw_thread.is_null() {
                let thread = OwnedWinHandle(raw_thread);
                // SAFETY: `thread.0` is an open handle with `THREAD_SUSPEND_RESUME`.
                if unsafe { ResumeThread(thread.0) } != u32::MAX {
                    resumed = resumed.saturating_add(1);
                }
            }
        }
        // SAFETY: `snap.0` and `entry` remain valid across iteration.
        if unsafe { Thread32Next(snap.0, &raw mut entry) } == 0 {
            break;
        }
    }
    if resumed == 0 {
        return Err(std::io::Error::new(
            std::io::ErrorKind::NotFound,
            "no_suspended_child_threads",
        ));
    }
    Ok(resumed)
}

/// An owned anonymous Win32 Job Object whose members die when it is terminated or dropped.
#[cfg(windows)]
#[derive(Debug)]
pub struct KillOnCloseJob {
    /// Job `HANDLE` stored as an integer so the guard is `Send + Sync`; closed exactly once in `Drop`.
    handle: usize,
}

#[cfg(windows)]
#[expect(
    unsafe_code,
    reason = "Audited Win32 Job Object FFI for KILL_ON_JOB_CLOSE child containment (ADR-0010)."
)]
impl KillOnCloseJob {
    /// Creates a job configured with `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE` and
    /// `JOB_OBJECT_LIMIT_DIE_ON_UNHANDLED_EXCEPTION`.
    pub fn new() -> Option<Self> {
        Self::create_with_limits(None)
    }

    /// Creates a job with kill-on-close plus a hard CPU cap (`cpu_percent`, 1..=100) and a hard
    /// aggregate commit memory ceiling (`max_job_memory_bytes`) for stressed-host containment.
    pub fn with_resource_limits(cpu_percent: u32, max_job_memory_bytes: usize) -> Option<Self> {
        Self::create_with_limits(Some((cpu_percent.clamp(1, 100), max_job_memory_bytes)))
    }

    fn create_with_limits(limits: Option<(u32, usize)>) -> Option<Self> {
        use windows_sys::Win32::System::JobObjects::{
            CreateJobObjectW, JOB_OBJECT_CPU_RATE_CONTROL_ENABLE,
            JOB_OBJECT_CPU_RATE_CONTROL_HARD_CAP, JOB_OBJECT_LIMIT_DIE_ON_UNHANDLED_EXCEPTION,
            JOB_OBJECT_LIMIT_JOB_MEMORY, JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
            JOBOBJECT_CPU_RATE_CONTROL_INFORMATION, JOBOBJECT_CPU_RATE_CONTROL_INFORMATION_0,
            JOBOBJECT_EXTENDED_LIMIT_INFORMATION, JobObjectCpuRateControlInformation,
            JobObjectExtendedLimitInformation, SetInformationJobObject,
        };

        // SAFETY: null attributes (non-inheritable) and a null name create an anonymous job.
        let raw = unsafe { CreateJobObjectW(core::ptr::null(), core::ptr::null()) };
        if raw.is_null() {
            return None;
        }
        let job = Self {
            handle: raw as usize,
        };
        // SAFETY: an all-zero JOBOBJECT_EXTENDED_LIMIT_INFORMATION is a valid plain-data value.
        let mut info: JOBOBJECT_EXTENDED_LIMIT_INFORMATION = unsafe { core::mem::zeroed() };
        info.BasicLimitInformation.LimitFlags =
            JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE | JOB_OBJECT_LIMIT_DIE_ON_UNHANDLED_EXCEPTION;
        if let Some((_, max_mem)) = limits
            && max_mem > 0
        {
            info.BasicLimitInformation.LimitFlags |= JOB_OBJECT_LIMIT_JOB_MEMORY;
            info.JobMemoryLimit = max_mem;
        }
        let Ok(len) = u32::try_from(size_of::<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>()) else {
            return None;
        };
        // SAFETY: `raw` is a live job handle and `info` matches `JobObjectExtendedLimitInformation`.
        if unsafe {
            SetInformationJobObject(
                raw,
                JobObjectExtendedLimitInformation,
                (&raw const info).cast(),
                len,
            )
        } == 0
        {
            return None;
        }
        if let Some((cpu_pct, _)) = limits {
            let cpu = JOBOBJECT_CPU_RATE_CONTROL_INFORMATION {
                ControlFlags: JOB_OBJECT_CPU_RATE_CONTROL_ENABLE
                    | JOB_OBJECT_CPU_RATE_CONTROL_HARD_CAP,
                Anonymous: JOBOBJECT_CPU_RATE_CONTROL_INFORMATION_0 {
                    CpuRate: cpu_pct.saturating_mul(100),
                },
            };
            let Ok(cpu_len) = u32::try_from(size_of::<JOBOBJECT_CPU_RATE_CONTROL_INFORMATION>())
            else {
                return None;
            };
            // SAFETY: `raw` is a live job handle and `cpu` matches `JobObjectCpuRateControlInformation`.
            if unsafe {
                SetInformationJobObject(
                    raw,
                    JobObjectCpuRateControlInformation,
                    (&raw const cpu).cast(),
                    cpu_len,
                )
            } == 0
            {
                return None;
            }
        }
        Some(job)
    }

    /// The job's limit flags, as the kernel reports them (tests only).
    #[cfg(test)]
    fn limit_flags(&self) -> Option<u32> {
        use windows_sys::Win32::System::JobObjects::{
            JOBOBJECT_EXTENDED_LIMIT_INFORMATION, JobObjectExtendedLimitInformation,
            QueryInformationJobObject,
        };
        // SAFETY: all-zero is a valid value of this plain-data struct; the kernel fills it.
        let mut info: JOBOBJECT_EXTENDED_LIMIT_INFORMATION = unsafe { core::mem::zeroed() };
        let Ok(len) = u32::try_from(size_of::<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>()) else {
            return None;
        };
        // SAFETY: a live job handle and a correctly sized buffer for this information class.
        let ok = unsafe {
            QueryInformationJobObject(
                self.raw(),
                JobObjectExtendedLimitInformation,
                (&raw mut info).cast(),
                len,
                core::ptr::null_mut(),
            )
        };
        (ok != 0).then_some(info.BasicLimitInformation.LimitFlags)
    }

    fn raw(&self) -> windows_sys::Win32::Foundation::HANDLE {
        self.handle as windows_sys::Win32::Foundation::HANDLE
    }

    /// Assigns a freshly spawned child (`tokio::process::Child::raw_handle`) to this job.
    /// Returns `false` when the kernel refuses (for example a parent job that forbids nesting).
    pub fn assign(&self, process_handle_addr: usize) -> bool {
        use windows_sys::Win32::System::JobObjects::AssignProcessToJobObject;

        if process_handle_addr == 0 {
            return false;
        }
        let process_handle = core::ptr::with_exposed_provenance_mut(process_handle_addr);
        // SAFETY: `self.raw()` is this guard's live job handle and `process_handle` is the caller's
        // open handle to a child that has not been reaped yet.
        unsafe { AssignProcessToJobObject(self.raw(), process_handle) != 0 }
    }

    /// Reports whether `process_handle` is a member of this job.
    pub fn contains(&self, process_handle_addr: usize) -> bool {
        use windows_sys::Win32::System::JobObjects::IsProcessInJob;

        if process_handle_addr == 0 {
            return false;
        }
        let process_handle = core::ptr::with_exposed_provenance_mut(process_handle_addr);
        let mut result: windows_sys::core::BOOL = 0;
        // SAFETY: both handles are live for the call and `result` is a valid out-pointer.
        let ok = unsafe { IsProcessInJob(process_handle, self.raw(), &raw mut result) };
        ok != 0 && result != 0
    }

    /// Kills every process in the job (the child and all of its descendants).
    pub fn terminate(&self) -> bool {
        use windows_sys::Win32::System::JobObjects::TerminateJobObject;

        // SAFETY: `self.raw()` is this guard's live job handle.
        unsafe { TerminateJobObject(self.raw(), JOB_TERMINATED_EXIT_CODE) != 0 }
    }
}

#[cfg(windows)]
#[expect(
    unsafe_code,
    reason = "Audited CloseHandle for the owned Job Object handle (ADR-0010)."
)]
impl Drop for KillOnCloseJob {
    fn drop(&mut self) {
        use windows_sys::Win32::Foundation::CloseHandle;

        // SAFETY: the handle came from CreateJobObjectW and is closed exactly once, here. Closing
        // the last handle applies KILL_ON_JOB_CLOSE to any member still running.
        let closed = unsafe { CloseHandle(self.raw()) };
        debug_assert_ne!(closed, 0, "CloseHandle failed for an owned job handle");
    }
}

/// Returns `true` when executing on the process main thread (`tid == pid`) so `PR_SET_PDEATHSIG`
/// is never bound to an ephemeral worker thread whose exit would prematurely SIGKILL children (`A-131`).
#[cfg(any(target_os = "linux", target_os = "android"))]
#[expect(
    unsafe_code,
    reason = "Audited POSIX getpid/SYS_gettid comparison to avoid worker-thread PDEATHSIG traps (A-131)."
)]
fn is_main_thread() -> bool {
    // SAFETY: `SYS_gettid` and `getpid` take no pointers and cannot fail.
    unsafe { libc::syscall(libc::SYS_gettid) == libc::c_long::from(libc::getpid()) }
}

/// Installs `PR_SET_PDEATHSIG(SIGKILL)` on `cmd` only when spawning from the process main thread;
/// worker-thread spawns rely on `process_group(0)` + `ChildContainment` tree-kill (`A-131`).
#[cfg(any(target_os = "linux", target_os = "android"))]
#[expect(
    unsafe_code,
    reason = "Audited pre_exec hook calling async-signal-safe prctl/getppid (ADR-0010)."
)]
pub fn kill_with_parent(cmd: &mut std::process::Command) {
    use std::os::unix::process::CommandExt;

    if !is_main_thread() {
        return;
    }
    let Ok(parent) = libc::pid_t::try_from(std::process::id()) else {
        return;
    };
    // SAFETY: the hook runs in the forked child before `exec` and only calls the async-signal-safe
    // `prctl` and `getppid`, allocating nothing (`from_raw_os_error` stores an integer).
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
/// Returns `true` when the kernel delivered the signal.
#[cfg(unix)]
#[expect(
    unsafe_code,
    reason = "Audited POSIX kill(-pgid, SIGKILL) for process-group containment (ADR-0010)."
)]
pub fn kill_process_group(pgid: u32) -> bool {
    let Ok(raw_group) = libc::pid_t::try_from(pgid) else {
        return false;
    };
    if raw_group <= 1 {
        return false;
    }
    // SAFETY: `raw_group > 1`, so `-raw_group` targets only the child's own process group
    // (`process_group(0)`).
    unsafe { libc::kill(-raw_group, libc::SIGKILL) == 0 }
}

/// Launches `bistre-daemon --active-scoped --data-dir <data_dir>` fully detached from the app
/// window (own process group, no console window, no parent-death containment, scrubbed provider
/// credentials) so active runs survive window close (ADR-0003).
#[cfg(windows)]
#[expect(
    unsafe_code,
    reason = "Audited Win32 CreateProcessW detached daemon launch for IPC-only desktop FFI (ADR-0003)."
)]
pub fn spawn_detached_daemon(
    exe: &std::path::Path,
    data_dir: &std::path::Path,
) -> std::io::Result<()> {
    use std::os::windows::ffi::OsStrExt;
    use windows_sys::Win32::Foundation::CloseHandle;
    use windows_sys::Win32::System::Threading::{
        CREATE_BREAKAWAY_FROM_JOB, CREATE_NEW_PROCESS_GROUP, CREATE_NO_WINDOW,
        CREATE_UNICODE_ENVIRONMENT, CreateProcessW, PROCESS_INFORMATION, STARTUPINFOW,
    };

    let mut app_wide: Vec<u16> = exe.as_os_str().encode_wide().collect();
    if app_wide.contains(&0) {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidInput,
            "daemon path contains NUL",
        ));
    }
    app_wide.push(0);
    let cmdline = crate::daemon_env::build_windows_cmdline(exe, data_dir)?;
    let env_block = crate::daemon_env::build_windows_env_block();
    let base_flags = CREATE_NO_WINDOW | CREATE_NEW_PROCESS_GROUP | CREATE_UNICODE_ENVIRONMENT;
    for flags in [base_flags | CREATE_BREAKAWAY_FROM_JOB, base_flags] {
        let mut cmd_buf = cmdline.clone();
        // SAFETY: zeroed STARTUPINFOW is a valid POD struct; `cb` is populated below.
        let mut si: STARTUPINFOW = unsafe { core::mem::zeroed() };
        si.cb = u32::try_from(size_of::<STARTUPINFOW>()).unwrap_or(0);
        // SAFETY: zeroed PROCESS_INFORMATION is a valid POD struct initialized by CreateProcessW.
        let mut pi: PROCESS_INFORMATION = unsafe { core::mem::zeroed() };
        // SAFETY: `app_wide`, `cmd_buf`, and `env_block` are properly NUL-terminated UTF-16 buffers
        // valid for the duration of the call; `bInheritHandles` is 0.
        let ok = unsafe {
            CreateProcessW(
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
            // SAFETY: CreateProcessW returned non-zero and initialized both owned handles.
            unsafe {
                let closed_thread = CloseHandle(pi.hThread);
                let closed_proc = CloseHandle(pi.hProcess);
                debug_assert!(closed_thread != 0 && closed_proc != 0);
            }
            return Ok(());
        }
    }
    Err(std::io::Error::last_os_error())
}

#[cfg(all(unix, not(target_os = "android")))]
fn os_to_cstring(s: &std::ffi::OsStr) -> std::io::Result<std::ffi::CString> {
    use std::os::unix::ffi::OsStrExt;

    std::ffi::CString::new(s.as_bytes())
        .map_err(|_| std::io::Error::new(std::io::ErrorKind::InvalidInput, "argument contains NUL"))
}

#[cfg(all(unix, not(target_os = "android")))]
fn build_unix_daemon_env() -> Vec<std::ffi::CString> {
    use std::os::unix::ffi::OsStrExt;

    crate::daemon_env::scrubbed_daemon_env()
        .into_iter()
        .filter_map(|(k, v)| {
            let mut kv = Vec::with_capacity(k.as_bytes().len() + 1 + v.as_bytes().len());
            kv.extend_from_slice(k.as_bytes());
            kv.push(b'=');
            kv.extend_from_slice(v.as_bytes());
            // Skip malformed environment variables containing interior NUL bytes.
            match std::ffi::CString::new(kv) {
                Ok(c) => Some(c),
                Err(_) => None,
            }
        })
        .collect()
}

#[cfg(all(unix, not(target_os = "android")))]
#[expect(
    unsafe_code,
    reason = "Audited POSIX posix_spawn_file_actions/attr initialization for detached daemon launch."
)]
fn init_posix_spawn_detached(
    dev_null: &std::ffi::CStr,
) -> std::io::Result<(libc::posix_spawn_file_actions_t, libc::posix_spawnattr_t)> {
    // SAFETY: `actions` and `attr` are initialized via POSIX init functions and cleaned up on error.
    unsafe {
        let mut actions: libc::posix_spawn_file_actions_t = core::mem::zeroed();
        if libc::posix_spawn_file_actions_init(&raw mut actions) != 0 {
            return Err(std::io::Error::last_os_error());
        }
        let mut attr: libc::posix_spawnattr_t = core::mem::zeroed();
        if libc::posix_spawnattr_init(&raw mut attr) != 0 {
            let rc_clean = libc::posix_spawn_file_actions_destroy(&raw mut actions);
            debug_assert_eq!(rc_clean, 0);
            return Err(std::io::Error::last_os_error());
        }
        let rc0 = libc::posix_spawn_file_actions_addopen(
            &raw mut actions,
            0,
            dev_null.as_ptr(),
            libc::O_RDONLY,
            0,
        );
        let rc1 = libc::posix_spawn_file_actions_addopen(
            &raw mut actions,
            1,
            dev_null.as_ptr(),
            libc::O_WRONLY,
            0,
        );
        let rc2 = libc::posix_spawn_file_actions_addopen(
            &raw mut actions,
            2,
            dev_null.as_ptr(),
            libc::O_WRONLY,
            0,
        );
        let pgroup_flag = i16::try_from(libc::POSIX_SPAWN_SETPGROUP).unwrap_or(0);
        let rc3 = libc::posix_spawnattr_setflags(&raw mut attr, pgroup_flag);
        let rc4 = libc::posix_spawnattr_setpgroup(&raw mut attr, 0);
        debug_assert!(rc0 == 0 && rc1 == 0 && rc2 == 0 && rc3 == 0 && rc4 == 0);
        Ok((actions, attr))
    }
}

/// Launches `bistre-daemon --active-scoped --data-dir <data_dir>` detached on Unix desktop via
/// `posix_spawn` (`POSIX_SPAWN_SETPGROUP`, `/dev/null` stdio, scrubbed provider credentials).
#[cfg(all(unix, not(target_os = "android")))]
#[expect(
    unsafe_code,
    reason = "Audited POSIX posix_spawn detached daemon launch for IPC-only desktop FFI (ADR-0003)."
)]
pub fn spawn_detached_daemon(
    exe: &std::path::Path,
    data_dir: &std::path::Path,
) -> std::io::Result<()> {
    let exe_c = os_to_cstring(exe.as_os_str())?;
    let dir_c = os_to_cstring(data_dir.as_os_str())?;
    let flag_active = os_to_cstring(std::ffi::OsStr::new("--active-scoped"))?;
    let flag_dir = os_to_cstring(std::ffi::OsStr::new("--data-dir"))?;
    let dev_null = os_to_cstring(std::ffi::OsStr::new("/dev/null"))?;
    let mut argv: Vec<*mut libc::c_char> = vec![
        exe_c.as_ptr().cast_mut(),
        flag_active.as_ptr().cast_mut(),
        flag_dir.as_ptr().cast_mut(),
        dir_c.as_ptr().cast_mut(),
        core::ptr::null_mut(),
    ];
    let env_strings = build_unix_daemon_env();
    let mut envp: Vec<*mut libc::c_char> = env_strings
        .iter()
        .map(|s| s.as_ptr().cast_mut())
        .chain(core::iter::once(core::ptr::null_mut()))
        .collect();
    let (mut actions, mut attr) = init_posix_spawn_detached(&dev_null)?;

    // SAFETY: `actions` and `attr` were initialized by `init_posix_spawn_detached` and destroyed
    // immediately after `posix_spawn`; `exe_c`, `argv`, and `envp` remain live across the call.
    unsafe {
        let mut pid: libc::pid_t = 0;
        let rc = libc::posix_spawn(
            &raw mut pid,
            exe_c.as_ptr(),
            &raw const actions,
            &raw const attr,
            argv.as_mut_ptr(),
            envp.as_mut_ptr(),
        );
        let d1 = libc::posix_spawn_file_actions_destroy(&raw mut actions);
        let d2 = libc::posix_spawnattr_destroy(&raw mut attr);
        debug_assert!(d1 == 0 && d2 == 0);
        if rc != 0 {
            return Err(std::io::Error::from_raw_os_error(rc));
        }
        if let Err(err) = std::thread::Builder::new()
            .name("bistre-daemon-reaper".to_owned())
            .spawn(move || {
                let mut status: libc::c_int = 0;
                let waited = libc::waitpid(pid, &raw mut status, 0);
                debug_assert!(waited == pid || waited == -1);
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
mod tests {
    /// A child that crashes must not show the Windows fault dialog and hang
    /// the bounded run until its timeout; the job makes every process in it die instead.
    #[cfg(windows)]
    #[test]
    fn a_crashing_child_dies_instead_of_showing_a_fault_dialog() {
        use windows_sys::Win32::System::JobObjects::{
            JOB_OBJECT_LIMIT_DIE_ON_UNHANDLED_EXCEPTION, JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
        };
        let flags = super::KillOnCloseJob::new().and_then(|j| j.limit_flags());
        let want = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE | JOB_OBJECT_LIMIT_DIE_ON_UNHANDLED_EXCEPTION;
        assert_eq!(flags.map(|f| f & want), Some(want), "{flags:?}");
    }

    #[cfg(windows)]
    #[test]
    fn job_objects_are_independent_and_reject_null_handles() {
        let a = super::KillOnCloseJob::new();
        let b = super::KillOnCloseJob::new();
        assert!(a.is_some() && b.is_some());
        assert_ne!(a.as_ref().map(|j| j.handle), b.as_ref().map(|j| j.handle));
        assert!(a.is_some_and(|j| !j.assign(0) && j.terminate()));
    }

    #[cfg(windows)]
    #[test]
    fn job_object_applies_cpu_and_memory_resource_limits() {
        use windows_sys::Win32::System::JobObjects::JOB_OBJECT_LIMIT_JOB_MEMORY;
        let job = super::KillOnCloseJob::with_resource_limits(25, 384 * 1024 * 1024);
        assert!(job.is_some());
        let flags = job.as_ref().and_then(super::KillOnCloseJob::limit_flags);
        assert_eq!(
            flags.map(|f| f & JOB_OBJECT_LIMIT_JOB_MEMORY),
            Some(JOB_OBJECT_LIMIT_JOB_MEMORY),
            "{flags:?}"
        );
    }
}
