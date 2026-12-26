//! Audited OS child-process containment shims (`ADR-0010`, Spec 04).

#[cfg(unix)]
pub use crate::unix_guard::UnixProcessGroupGuard;
#[cfg(windows)]
pub use crate::windows_child_win32::SpawnedWindowsChild;

#[cfg(windows)]
#[expect(
    unsafe_code,
    reason = "Audited Win32 child-process containment, Job Object, and detached-daemon FFI shims (ADR-0010, ADR-0003)."
)]
#[path = "containment_win32.rs"]
mod win32;

#[cfg(windows)]
pub use win32::{
    JOB_TERMINATED_EXIT_CODE, KillOnCloseJob, spawn_contained_windows_process,
    spawn_detached_daemon,
};
#[cfg(windows)]
pub(crate) use win32::{close_win_handle, terminate_win_process, wait_win_process};

/// Installs `PR_SET_PDEATHSIG(SIGKILL)` on `cmd` on Linux/Android.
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
    let Ok(non_neg) = u32::try_from(raw_fd) else {
        return None;
    };
    let Ok(fd) = libc::c_int::try_from(non_neg) else {
        return None;
    };
    // SAFETY: `fd` is a freshly allocated valid non-negative file descriptor owned exclusively here.
    Some(unsafe { std::os::fd::OwnedFd::from_raw_fd(fd) })
}

#[cfg(all(unix, not(target_os = "android")))]
struct PosixSpawnFileActions {
    raw: libc::posix_spawn_file_actions_t,
}

#[cfg(all(unix, not(target_os = "android")))]
#[expect(
    unsafe_code,
    reason = "Audited RAII wrapper for POSIX posix_spawn_file_actions_t (ADR-0003)."
)]
impl PosixSpawnFileActions {
    fn new() -> std::io::Result<Self> {
        // SAFETY: `posix_spawn_file_actions_init` initializes `raw`; destroyed in `Drop`.
        let mut raw: libc::posix_spawn_file_actions_t = unsafe { core::mem::zeroed() };
        // SAFETY: `raw` is valid aligned storage for `posix_spawn_file_actions_t`.
        let rc = unsafe { libc::posix_spawn_file_actions_init(&raw mut raw) };
        if rc != 0 {
            return Err(std::io::Error::from_raw_os_error(rc));
        }
        Ok(Self { raw })
    }

    fn add_open(
        &mut self,
        fd: libc::c_int,
        path: &std::ffi::CStr,
        oflag: libc::c_int,
        mode: libc::mode_t,
    ) -> std::io::Result<()> {
        // SAFETY: `self.raw` is initialized and `path` is a valid NUL-terminated C string.
        let rc = unsafe {
            libc::posix_spawn_file_actions_addopen(
                &raw mut self.raw,
                fd,
                path.as_ptr(),
                oflag,
                mode,
            )
        };
        if rc != 0 {
            return Err(std::io::Error::from_raw_os_error(rc));
        }
        Ok(())
    }

    fn as_ptr(&self) -> *const libc::posix_spawn_file_actions_t {
        &raw const self.raw
    }
}

#[cfg(all(unix, not(target_os = "android")))]
#[expect(
    unsafe_code,
    reason = "Audited RAII Drop for POSIX posix_spawn_file_actions_t (ADR-0003)."
)]
impl Drop for PosixSpawnFileActions {
    fn drop(&mut self) {
        // SAFETY: `self.raw` was initialized by `posix_spawn_file_actions_init` in `Self::new`.
        let rc = unsafe { libc::posix_spawn_file_actions_destroy(&raw mut self.raw) };
        debug_assert_eq!(rc, 0);
    }
}

#[cfg(all(unix, any(not(target_os = "android"), test)))]
struct PosixSpawnAttr {
    raw: libc::posix_spawnattr_t,
}

#[cfg(all(unix, any(not(target_os = "android"), test)))]
#[expect(
    unsafe_code,
    reason = "Audited RAII wrapper for POSIX posix_spawnattr_t (ADR-0003, ADR-0010)."
)]
impl PosixSpawnAttr {
    fn new() -> std::io::Result<Self> {
        // SAFETY: `posix_spawnattr_init` initializes `raw`; destroyed in `Drop`.
        let mut raw: libc::posix_spawnattr_t = unsafe { core::mem::zeroed() };
        // SAFETY: `raw` is valid aligned storage for `posix_spawnattr_t`.
        let rc = unsafe { libc::posix_spawnattr_init(&raw mut raw) };
        if rc != 0 {
            return Err(std::io::Error::from_raw_os_error(rc));
        }
        Ok(Self { raw })
    }

    fn set_new_process_group(&mut self) -> std::io::Result<()> {
        let pgroup_flag = i16::try_from(libc::POSIX_SPAWN_SETPGROUP).map_err(|_| {
            std::io::Error::new(
                std::io::ErrorKind::InvalidInput,
                "invalid POSIX_SPAWN_SETPGROUP flag",
            )
        })?;
        // SAFETY: `self.raw` is initialized via `posix_spawnattr_init`.
        let rc = unsafe { libc::posix_spawnattr_setflags(&raw mut self.raw, pgroup_flag) };
        if rc != 0 {
            return Err(std::io::Error::from_raw_os_error(rc));
        }
        // SAFETY: `self.raw` is initialized and pgroup `0` places the child in its own group.
        let rc = unsafe { libc::posix_spawnattr_setpgroup(&raw mut self.raw, 0) };
        if rc != 0 {
            return Err(std::io::Error::from_raw_os_error(rc));
        }
        Ok(())
    }

    fn as_ptr(&self) -> *const libc::posix_spawnattr_t {
        &raw const self.raw
    }
}

#[cfg(all(unix, any(not(target_os = "android"), test)))]
#[expect(
    unsafe_code,
    reason = "Audited RAII Drop for POSIX posix_spawnattr_t (ADR-0003, ADR-0010)."
)]
impl Drop for PosixSpawnAttr {
    fn drop(&mut self) {
        // SAFETY: `self.raw` was initialized by `posix_spawnattr_init` in `Self::new`.
        let rc = unsafe { libc::posix_spawnattr_destroy(&raw mut self.raw) };
        debug_assert_eq!(rc, 0);
    }
}

#[cfg(all(unix, not(target_os = "android")))]
#[expect(
    unsafe_code,
    reason = "Audited POSIX waitpid loop to reap detached daemon child without zombies (ADR-0003)."
)]
fn reap_detached_child(pid: libc::pid_t) {
    let mut status: libc::c_int = 0;
    loop {
        // SAFETY: `pid` is a child process spawned by `posix_spawn` in `spawn_detached_daemon`.
        let waited = unsafe { libc::waitpid(pid, &raw mut status, 0) };
        if waited == pid {
            break;
        }
        if waited == -1 {
            if std::io::Error::last_os_error().raw_os_error() == Some(libc::EINTR) {
                continue;
            }
            break;
        }
        break;
    }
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
    let mut actions = PosixSpawnFileActions::new()?;
    let mut attr = PosixSpawnAttr::new()?;
    for (fd, mode) in [
        (0, libc::O_RDONLY),
        (1, libc::O_WRONLY),
        (2, libc::O_WRONLY),
    ] {
        actions.add_open(fd, &dev_null, mode, 0)?;
    }
    attr.set_new_process_group()?;
    let mut pid: libc::pid_t = 0;
    let path_ptr = argv_strs.first().map_or(core::ptr::null(), |s| s.as_ptr());
    // SAFETY: `actions` and `attr` are RAII-initialized POSIX structs; `argv`/`envp` are NUL-terminated.
    let rc = unsafe {
        libc::posix_spawn(
            &raw mut pid,
            path_ptr,
            actions.as_ptr(),
            attr.as_ptr(),
            argv.as_mut_ptr(),
            envp.as_mut_ptr(),
        )
    };
    drop(actions);
    drop(attr);
    if rc != 0 {
        return Err(std::io::Error::from_raw_os_error(rc));
    }
    if let Err(err) = std::thread::Builder::new()
        .name("bistre-daemon-reaper".to_owned())
        .spawn(move || reap_detached_child(pid))
    {
        debug_assert_ne!(err.kind(), std::io::ErrorKind::InvalidInput);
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

#[cfg(all(test, unix))]
#[expect(
    unsafe_code,
    reason = "Audited POSIX posix_spawn test helper for UnixProcessGroupGuard unit tests."
)]
fn spawn_test_sleeper_pgroup() -> std::io::Result<u32> {
    let exe = ["/bin/sleep", "/usr/bin/sleep"]
        .into_iter()
        .find(|p| std::fs::File::open(p).is_ok())
        .ok_or_else(|| std::io::Error::new(std::io::ErrorKind::NotFound, "sleep not found"))?;
    let exe_c = std::ffi::CString::new(exe)
        .map_err(|_| std::io::Error::new(std::io::ErrorKind::InvalidInput, "bad exe"))?;
    let arg_c = std::ffi::CString::new("60")
        .map_err(|_| std::io::Error::new(std::io::ErrorKind::InvalidInput, "bad arg"))?;
    let mut argv: [*mut libc::c_char; 3] = [
        exe_c.as_ptr().cast_mut(),
        arg_c.as_ptr().cast_mut(),
        core::ptr::null_mut(),
    ];
    let mut envp: [*mut libc::c_char; 1] = [core::ptr::null_mut()];
    let mut attr = PosixSpawnAttr::new()?;
    attr.set_new_process_group()?;
    let mut pid: libc::pid_t = 0;
    // SAFETY: `attr` is initialized via `PosixSpawnAttr`; `argv`/`envp` are NUL-terminated.
    let rc = unsafe {
        libc::posix_spawn(
            &raw mut pid,
            exe_c.as_ptr(),
            core::ptr::null(),
            attr.as_ptr(),
            argv.as_mut_ptr(),
            envp.as_mut_ptr(),
        )
    };
    drop(attr);
    if rc != 0 {
        return Err(std::io::Error::from_raw_os_error(rc));
    }
    u32::try_from(pid)
        .map_err(|_| std::io::Error::new(std::io::ErrorKind::InvalidData, "invalid pid"))
}

#[cfg(all(test, unix, not(target_os = "android")))]
#[expect(
    unsafe_code,
    reason = "Audited POSIX mkfifo/getpgid/kill test helpers for spawn_detached_daemon unit tests."
)]
fn test_mkfifo(path: &std::path::Path) -> std::io::Result<()> {
    let path_c = crate::daemon_env::os_to_cstring(path.as_os_str())?;
    // SAFETY: `path_c` is a valid NUL-terminated path string.
    if unsafe { libc::mkfifo(path_c.as_ptr(), 0o600) } != 0 {
        return Err(std::io::Error::last_os_error());
    }
    Ok(())
}

#[cfg(all(test, unix, not(target_os = "android")))]
#[expect(
    unsafe_code,
    reason = "Audited POSIX getpgid test helper for spawn_detached_daemon unit tests."
)]
fn test_getpgid(pid: libc::pid_t) -> std::io::Result<libc::pid_t> {
    // SAFETY: `getpgid` reads the process group ID of `pid` without side effects.
    let group_id = unsafe { libc::getpgid(pid) };
    if group_id == -1 {
        return Err(std::io::Error::last_os_error());
    }
    Ok(group_id)
}

#[cfg(all(test, unix, not(target_os = "android")))]
#[expect(
    unsafe_code,
    reason = "Audited POSIX kill(pid, 0) test helper to verify detached child reaping."
)]
fn test_process_is_reaped(pid: libc::pid_t) -> bool {
    // SAFETY: signal `0` checks PID existence without delivering a signal.
    let rc = unsafe { libc::kill(pid, 0) };
    rc == -1 && std::io::Error::last_os_error().raw_os_error() == Some(libc::ESRCH)
}

#[cfg(all(test, unix))]
#[expect(
    unsafe_code,
    reason = "Audited POSIX waitpid/kill test helper for UnixProcessGroupGuard unit tests."
)]
fn reap_test_child_signal(pid: u32, force_kill: bool) -> Option<libc::c_int> {
    let Ok(raw_pid) = libc::pid_t::try_from(pid) else {
        return None;
    };
    // SAFETY: `raw_pid` is a child process spawned by `spawn_test_sleeper_pgroup`.
    unsafe {
        if force_kill {
            let _killed = kill_process_group(pid);
        }
        let mut status: libc::c_int = 0;
        if libc::waitpid(raw_pid, &raw mut status, 0) != raw_pid {
            return None;
        }
        libc::WIFSIGNALED(status).then(|| libc::WTERMSIG(status))
    }
}

#[cfg(test)]
#[path = "containment_tests.rs"]
mod tests;
