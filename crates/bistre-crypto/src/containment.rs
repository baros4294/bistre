//! Audited OS child-process containment shims (`ADR-0010`, Spec 04).

#[path = "containment_readiness.rs"]
mod readiness;

pub use readiness::DaemonReadinessOutcome;
#[cfg(not(any(windows, all(unix, not(target_os = "android")))))]
pub use readiness::DaemonReadyNotifier;
#[cfg(not(windows))]
pub use readiness::{DaemonReadiness, spawn_detached_daemon, spawn_detached_with_readiness};

#[cfg(unix)]
pub use crate::unix_guard::UnixProcessGroupGuard;
#[cfg(windows)]
pub use crate::windows_child_win32::SpawnedWindowsChild;

#[cfg(all(unix, any(not(target_os = "android"), test)))]
#[expect(
    unsafe_code,
    reason = "Audited POSIX posix_spawn, readiness pipe, and detached-daemon FFI shims (ADR-0010, ADR-0003)."
)]
#[path = "containment_unix.rs"]
mod unix_posix;

#[cfg(all(unix, not(target_os = "android")))]
pub use unix_posix::{DAEMON_READY_BYTE, DaemonReadyNotifier};

#[cfg(all(unix, not(target_os = "android")))]
use unix_posix::{
    PollStep, poll_readiness_fd, spawn_detached_daemon_unix, try_read_readiness_byte,
};

#[cfg(windows)]
#[expect(
    unsafe_code,
    reason = "Audited Win32 child-process containment, Job Object, and detached-daemon FFI shims (ADR-0010, ADR-0003)."
)]
#[path = "containment_win32.rs"]
mod win32;

#[cfg(windows)]
pub use win32::{
    DaemonReadiness, DaemonReadyNotifier, JOB_TERMINATED_EXIT_CODE, KillOnCloseJob,
    spawn_contained_windows_process, spawn_detached_daemon, spawn_detached_with_readiness,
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
    let Ok(g) = libc::pid_t::try_from(pgid) else {
        return false;
    };
    if g <= 1 {
        return false;
    }
    // SAFETY: `g > 1`, so `-g` targets only the child's own process group; if the child moved
    // groups or already exited the group leader, fall back to direct PID termination.
    unsafe { libc::kill(-g, libc::SIGKILL) == 0 || libc::kill(g, libc::SIGKILL) == 0 }
}

/// Observes whether direct Unix child `pid` has exited without reaping it (`waitid` + `WNOWAIT`).
///
/// When `blocking` is `false`, passes `WNOHANG` and returns `Ok(false)` while the child is still
/// running. When `blocking` is `true`, blocks until the child exits (retrying on `EINTR`).
/// Returns `Ok(true)` once the child has exited (or is already reaped, `ECHILD`), leaving the
/// unreaped zombie pinning its PGID until the caller terminates the process group and reaps it.
#[cfg(unix)]
#[expect(
    unsafe_code,
    reason = "Audited POSIX waitid(P_PID, WEXITED | WNOWAIT) non-consuming child exit observation (ADR-0010)."
)]
pub fn observe_unix_child_exited(pid: u32, blocking: bool) -> std::io::Result<bool> {
    let invalid_pid =
        || std::io::Error::new(std::io::ErrorKind::InvalidInput, "invalid unix child pid");
    let signed_pid = libc::pid_t::try_from(pid).map_err(|_| invalid_pid())?;
    if signed_pid <= 1 {
        return Err(invalid_pid());
    }
    let raw_pid = libc::id_t::try_from(signed_pid).map_err(|_| invalid_pid())?;
    let flags = if blocking {
        libc::WEXITED | libc::WNOWAIT
    } else {
        libc::WEXITED | libc::WNOHANG | libc::WNOWAIT
    };
    loop {
        // SAFETY: `siginfo_t` is a plain C struct zero-initialized before `waitid` populates it.
        let mut info: libc::siginfo_t = unsafe { core::mem::zeroed() };
        // SAFETY: `P_PID` with `raw_pid` and `WNOWAIT` observes child exit without reaping.
        let rc = unsafe { libc::waitid(libc::P_PID, raw_pid, &raw mut info, flags) };
        if rc == 0 {
            #[cfg(any(target_os = "linux", target_os = "android"))]
            // SAFETY: `info` was zero-initialized and populated by `waitid(P_PID, ..., WEXITED)`.
            let exited_pid = unsafe { info.si_pid() };
            #[cfg(not(any(target_os = "linux", target_os = "android")))]
            let exited_pid = info.si_pid;
            return Ok(exited_pid != 0);
        }
        let err = std::io::Error::last_os_error();
        if err.raw_os_error() == Some(libc::EINTR) {
            continue;
        }
        if err.raw_os_error() == Some(libc::ECHILD) {
            return Ok(true);
        }
        return Err(err);
    }
}

#[cfg(all(test, unix))]
#[expect(
    unsafe_code,
    reason = "Audited POSIX test helpers for UnixProcessGroupGuard and detached daemon unit tests."
)]
#[path = "containment_unix_tests_support.rs"]
mod unix_test_helpers;

#[cfg(all(test, unix))]
use unix_test_helpers::{reap_test_child_signal, spawn_test_sleeper_pgroup};
#[cfg(all(test, unix, not(target_os = "android")))]
use unix_test_helpers::{test_getpgid, test_mkfifo, test_process_is_reaped};

#[cfg(test)]
#[path = "containment_tests.rs"]
mod tests;
