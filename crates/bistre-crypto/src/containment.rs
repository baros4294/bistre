//! Audited OS child-process containment shims (`ADR-0010`, Spec 04).

#[path = "containment_readiness.rs"]
mod readiness;

pub use readiness::DaemonReadinessOutcome;
#[cfg(not(any(windows, all(unix, not(target_os = "android")))))]
pub use readiness::DaemonReadyNotifier;
#[cfg(not(windows))]
pub use readiness::{DaemonReadiness, spawn_detached_daemon, spawn_detached_daemon_with_readiness};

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
    spawn_contained_windows_process, spawn_detached_daemon, spawn_detached_daemon_with_readiness,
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
