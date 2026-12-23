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
    let Ok(non_neg) = u32::try_from(raw_fd) else {
        return None;
    };
    let Ok(fd) = libc::c_int::try_from(non_neg) else {
        return None;
    };
    // SAFETY: `fd` is a freshly allocated valid non-negative file descriptor owned exclusively here.
    Some(unsafe { std::os::fd::OwnedFd::from_raw_fd(fd) })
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

#[cfg(all(test, unix))]
#[expect(
    unsafe_code,
    reason = "Audited POSIX posix_spawn/waitpid test helpers for UnixProcessGroupGuard unit tests."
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
    // SAFETY: `attr` is initialized and destroyed locally; `argv`/`envp` are NUL-terminated.
    unsafe {
        let mut attr: libc::posix_spawnattr_t = core::mem::zeroed();
        if libc::posix_spawnattr_init(&raw mut attr) != 0 {
            return Err(std::io::Error::last_os_error());
        }
        let pgroup_flag = i16::try_from(libc::POSIX_SPAWN_SETPGROUP).unwrap_or(0);
        debug_assert_eq!(
            libc::posix_spawnattr_setflags(&raw mut attr, pgroup_flag),
            0
        );
        debug_assert_eq!(libc::posix_spawnattr_setpgroup(&raw mut attr, 0), 0);
        let mut pid: libc::pid_t = 0;
        let rc = libc::posix_spawn(
            &raw mut pid,
            exe_c.as_ptr(),
            core::ptr::null(),
            &raw const attr,
            argv.as_mut_ptr(),
            envp.as_mut_ptr(),
        );
        debug_assert_eq!(libc::posix_spawnattr_destroy(&raw mut attr), 0);
        if rc != 0 {
            return Err(std::io::Error::from_raw_os_error(rc));
        }
        u32::try_from(pid)
            .map_err(|_| std::io::Error::new(std::io::ErrorKind::InvalidData, "invalid pid"))
    }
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
