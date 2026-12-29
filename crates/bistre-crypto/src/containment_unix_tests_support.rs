//! Audited POSIX test helpers for `containment_tests.rs`.

use super::kill_process_group;
use super::unix_posix::PosixSpawnAttr;

pub(super) fn spawn_test_sleeper_pgroup() -> std::io::Result<u32> {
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

#[cfg(not(target_os = "android"))]
pub(super) fn test_mkfifo(path: &std::path::Path) -> std::io::Result<()> {
    let path_c = crate::daemon_env::os_to_cstring(path.as_os_str())?;
    // SAFETY: `path_c` is a valid NUL-terminated path string.
    if unsafe { libc::mkfifo(path_c.as_ptr(), 0o600) } != 0 {
        return Err(std::io::Error::last_os_error());
    }
    Ok(())
}

#[cfg(not(target_os = "android"))]
pub(super) fn test_getpgid(pid: libc::pid_t) -> std::io::Result<libc::pid_t> {
    // SAFETY: `getpgid` reads the process group ID of `pid` without side effects.
    let group_id = unsafe { libc::getpgid(pid) };
    if group_id == -1 {
        return Err(std::io::Error::last_os_error());
    }
    Ok(group_id)
}

#[cfg(not(target_os = "android"))]
pub(super) fn test_process_is_reaped(pid: libc::pid_t) -> bool {
    // SAFETY: signal `0` checks PID existence without delivering a signal.
    let rc = unsafe { libc::kill(pid, 0) };
    rc == -1 && std::io::Error::last_os_error().raw_os_error() == Some(libc::ESRCH)
}

pub(super) fn reap_test_child_signal(pid: u32, force_kill: bool) -> Option<libc::c_int> {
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
