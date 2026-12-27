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
    DaemonReadiness, DaemonReadyNotifier, JOB_TERMINATED_EXIT_CODE, KillOnCloseJob,
    spawn_contained_windows_process, spawn_detached_daemon, spawn_detached_daemon_with_readiness,
};
#[cfg(windows)]
pub(crate) use win32::{close_win_handle, terminate_win_process, wait_win_process};

/// Outcome of waiting on a newly spawned daemon's OS readiness channel.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DaemonReadinessOutcome {
    /// The daemon bound its local IPC listener and signaled readiness.
    Ready,
    /// The daemon closed the readiness channel or exited before signaling readiness.
    ExitedEarly,
    /// The bounded readiness timeout elapsed without signal or exit.
    TimedOut,
}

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

    fn add_dup2(&mut self, fd: libc::c_int, new_fd: libc::c_int) -> std::io::Result<()> {
        // SAFETY: `self.raw` is initialized and `fd`/`new_fd` are file descriptor numbers.
        let rc = unsafe { libc::posix_spawn_file_actions_adddup2(&raw mut self.raw, fd, new_fd) };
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

#[cfg(all(unix, not(target_os = "android")))]
const DAEMON_READY_FD: libc::c_int = 3;
/// Single byte written by `bistre-daemon` to its inherited readiness pipe once IPC is bound.
#[cfg(all(unix, not(target_os = "android")))]
pub const DAEMON_READY_BYTE: u8 = b'1';

/// Parent-side OS readiness channel for a detached Unix `bistre-daemon` launch.
#[cfg(all(unix, not(target_os = "android")))]
#[derive(Debug)]
pub struct DaemonReadiness {
    read_fd: std::os::fd::OwnedFd,
}

#[cfg(all(unix, not(target_os = "android")))]
impl DaemonReadiness {
    /// Extracts the non-blocking `O_CLOEXEC` read end for async reactor integration (`AsyncFd`).
    pub fn into_read_fd(self) -> std::os::fd::OwnedFd {
        self.read_fd
    }

    /// Synchronously waits up to `timeout` for the daemon to signal readiness or exit.
    #[expect(
        unsafe_code,
        reason = "Audited POSIX poll(2) wait on owned readiness pipe FD (ADR-0003)."
    )]
    pub fn wait_timeout(&self, timeout: std::time::Duration) -> DaemonReadinessOutcome {
        use std::os::fd::AsRawFd;
        let deadline = std::time::Instant::now() + timeout;
        loop {
            match try_read_readiness_byte(&self.read_fd) {
                Ok(Some(true)) => return DaemonReadinessOutcome::Ready,
                Ok(Some(false)) | Err(_) => return DaemonReadinessOutcome::ExitedEarly,
                Ok(None) => {}
            }
            let remaining = deadline.saturating_duration_since(std::time::Instant::now());
            if remaining.is_zero() {
                return DaemonReadinessOutcome::TimedOut;
            }
            let ms =
                libc::c_int::try_from(remaining.as_millis().max(1)).unwrap_or(libc::c_int::MAX);
            let mut pfd = libc::pollfd {
                fd: self.read_fd.as_raw_fd(),
                events: libc::POLLIN,
                revents: 0,
            };
            // SAFETY: `pfd` points to a single valid `pollfd` for the owned `read_fd`.
            let rc = unsafe { libc::poll(&raw mut pfd, 1, ms) };
            if rc == 0 {
                return DaemonReadinessOutcome::TimedOut;
            }
            if rc < 0 && std::io::Error::last_os_error().raw_os_error() != Some(libc::EINTR) {
                return DaemonReadinessOutcome::ExitedEarly;
            }
        }
    }
}

#[cfg(all(unix, not(target_os = "android")))]
#[expect(
    unsafe_code,
    reason = "Audited POSIX non-blocking read(2) of one byte from owned readiness pipe FD (ADR-0003)."
)]
fn try_read_readiness_byte(fd: &std::os::fd::OwnedFd) -> std::io::Result<Option<bool>> {
    use std::os::fd::AsRawFd;
    let mut byte = 0_u8;
    loop {
        // SAFETY: `fd` is a valid owned pipe descriptor and `byte` is valid 1-byte storage.
        let n = unsafe { libc::read(fd.as_raw_fd(), (&raw mut byte).cast(), 1) };
        if n == 1 {
            return Ok(Some(byte == DAEMON_READY_BYTE));
        }
        if n == 0 {
            return Ok(Some(false));
        }
        let err = std::io::Error::last_os_error();
        if err.kind() == std::io::ErrorKind::Interrupted {
            continue;
        }
        if err.kind() == std::io::ErrorKind::WouldBlock {
            return Ok(None);
        }
        return Err(err);
    }
}

/// Child-side RAII readiness notifier for Unix `bistre-daemon` (`--ready-fd`).
#[cfg(all(unix, not(target_os = "android")))]
#[derive(Debug, Default)]
pub struct DaemonReadyNotifier {
    fd: Option<std::os::fd::OwnedFd>,
}

#[cfg(all(unix, not(target_os = "android")))]
impl DaemonReadyNotifier {
    /// Adopts an inherited readiness pipe FD (`>= 3`) and marks it `FD_CLOEXEC` so grandchildren
    /// never inherit it. Dropping without calling [`Self::notify`] closes the FD immediately.
    #[expect(
        unsafe_code,
        reason = "Audited POSIX fcntl/OwnedFd adoption of inherited --ready-fd (ADR-0003)."
    )]
    pub fn from_raw_fd(raw_fd: Option<i32>) -> Self {
        use std::os::fd::FromRawFd;
        let Some(fd) = raw_fd.filter(|&f| f >= DAEMON_READY_FD) else {
            return Self { fd: None };
        };
        // SAFETY: `F_GETFD` probes whether `fd` is open without modifying global state.
        let flags = unsafe { libc::fcntl(fd, libc::F_GETFD) };
        if flags < 0 {
            return Self { fd: None };
        }
        // SAFETY: `fd` is an open inherited readiness descriptor; mark `FD_CLOEXEC`.
        let set_rc = unsafe { libc::fcntl(fd, libc::F_SETFD, flags | libc::FD_CLOEXEC) };
        debug_assert_eq!(set_rc, 0);
        // SAFETY: `bistre-daemon` exclusively owns this inherited `--ready-fd` descriptor.
        let owned = unsafe { std::os::fd::OwnedFd::from_raw_fd(fd) };
        Self { fd: Some(owned) }
    }

    /// Signals readiness to the parent launcher and closes the inherited pipe FD.
    #[expect(
        unsafe_code,
        reason = "Audited POSIX write(2) of one readiness byte to owned pipe FD (ADR-0003)."
    )]
    pub fn notify(&mut self) {
        use std::os::fd::AsRawFd;
        let Some(owned) = self.fd.take() else {
            return;
        };
        let byte = DAEMON_READY_BYTE;
        loop {
            // SAFETY: `owned` is a valid write pipe descriptor and `byte` is 1-byte readable storage.
            let n = unsafe { libc::write(owned.as_raw_fd(), (&raw const byte).cast(), 1) };
            if n == 1
                || (n < 0 && std::io::Error::last_os_error().raw_os_error() != Some(libc::EINTR))
            {
                break;
            }
        }
        drop(owned);
    }
}

#[cfg(all(unix, not(target_os = "android")))]
#[expect(
    unsafe_code,
    reason = "Audited POSIX pipe/fcntl setup for detached daemon readiness signaling (ADR-0003)."
)]
fn create_unix_readiness_pipe() -> std::io::Result<(std::os::fd::OwnedFd, std::os::fd::OwnedFd)> {
    use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
    let mut fds = [-1_i32; 2];
    #[cfg(target_os = "linux")]
    // SAFETY: `fds` is a valid 2-element array for `pipe2`.
    let rc = unsafe { libc::pipe2(fds.as_mut_ptr(), libc::O_CLOEXEC) };
    #[cfg(not(target_os = "linux"))]
    // SAFETY: `fds` is a valid 2-element array for `pipe`.
    let rc = unsafe { libc::pipe(fds.as_mut_ptr()) };
    if rc != 0 {
        return Err(std::io::Error::last_os_error());
    }
    // SAFETY: `pipe`/`pipe2` succeeded and allocated two fresh owned file descriptors.
    let read_fd = unsafe { OwnedFd::from_raw_fd(fds[0]) };
    // SAFETY: `pipe`/`pipe2` succeeded and allocated two fresh owned file descriptors.
    let mut write_fd = unsafe { OwnedFd::from_raw_fd(fds[1]) };
    #[cfg(not(target_os = "linux"))]
    for fd in [read_fd.as_raw_fd(), write_fd.as_raw_fd()] {
        // SAFETY: `fd` is an owned descriptor just created by `pipe`.
        if unsafe { libc::fcntl(fd, libc::F_SETFD, libc::FD_CLOEXEC) } != 0 {
            return Err(std::io::Error::last_os_error());
        }
    }
    // SAFETY: `read_fd` is an owned descriptor; read current file status flags.
    let fl = unsafe { libc::fcntl(read_fd.as_raw_fd(), libc::F_GETFL) };
    if fl < 0 {
        return Err(std::io::Error::last_os_error());
    }
    // SAFETY: `read_fd` is an owned descriptor; enable `O_NONBLOCK` for async pipe / `poll`.
    if unsafe { libc::fcntl(read_fd.as_raw_fd(), libc::F_SETFL, fl | libc::O_NONBLOCK) } != 0 {
        return Err(std::io::Error::last_os_error());
    }
    if write_fd.as_raw_fd() == DAEMON_READY_FD {
        // SAFETY: relocate `write_fd` off `DAEMON_READY_FD` so `adddup2` always clears `FD_CLOEXEC`.
        let duped = unsafe {
            libc::fcntl(
                write_fd.as_raw_fd(),
                libc::F_DUPFD_CLOEXEC,
                DAEMON_READY_FD + 1,
            )
        };
        if duped < 0 {
            return Err(std::io::Error::last_os_error());
        }
        // SAFETY: `duped` is a freshly allocated descriptor owned exclusively here.
        write_fd = unsafe { OwnedFd::from_raw_fd(duped) };
    }
    Ok((read_fd, write_fd))
}

#[cfg(all(unix, not(target_os = "android")))]
#[expect(
    unsafe_code,
    reason = "Audited POSIX posix_spawn detached daemon launch (ADR-0003)."
)]
fn spawn_detached_daemon_unix(
    exe: &std::path::Path,
    data_dir: &std::path::Path,
    with_readiness: bool,
) -> std::io::Result<Option<DaemonReadiness>> {
    use std::os::fd::AsRawFd;
    let pipe = if with_readiness {
        Some(create_unix_readiness_pipe()?)
    } else {
        None
    };
    let ready_arg = with_readiness.then_some(DAEMON_READY_FD);
    let (argv_strs, dev_null) =
        crate::daemon_env::build_unix_detached_argv(exe, data_dir, ready_arg)?;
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
    if let Some((_, ref write_fd)) = pipe {
        actions.add_dup2(write_fd.as_raw_fd(), DAEMON_READY_FD)?;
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
    Ok(pipe.map(|(read_fd, write_fd)| {
        drop(write_fd);
        DaemonReadiness { read_fd }
    }))
}

/// Launches `bistre-daemon --active-scoped --data-dir <data_dir>` detached on Unix desktop.
#[cfg(all(unix, not(target_os = "android")))]
pub fn spawn_detached_daemon(
    exe: &std::path::Path,
    data_dir: &std::path::Path,
) -> std::io::Result<()> {
    spawn_detached_daemon_unix(exe, data_dir, false).map(|_| ())
}

/// Launches `bistre-daemon` detached on Unix desktop with an inherited readiness pipe (`--ready-fd 3`).
#[cfg(all(unix, not(target_os = "android")))]
pub fn spawn_detached_daemon_with_readiness(
    exe: &std::path::Path,
    data_dir: &std::path::Path,
) -> std::io::Result<DaemonReadiness> {
    spawn_detached_daemon_unix(exe, data_dir, true)?
        .ok_or_else(|| std::io::Error::other("readiness pipe missing after spawn"))
}

#[cfg(not(any(windows, all(unix, not(target_os = "android")))))]
#[derive(Debug)]
pub struct DaemonReadiness;

#[cfg(not(any(windows, all(unix, not(target_os = "android")))))]
impl DaemonReadiness {
    pub fn wait_timeout(&self, _timeout: std::time::Duration) -> DaemonReadinessOutcome {
        DaemonReadinessOutcome::TimedOut
    }
}

#[cfg(not(any(windows, all(unix, not(target_os = "android")))))]
#[derive(Debug, Default)]
pub struct DaemonReadyNotifier;

#[cfg(not(any(windows, all(unix, not(target_os = "android")))))]
impl DaemonReadyNotifier {
    pub fn notify(&mut self) {}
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

#[cfg(not(any(windows, all(unix, not(target_os = "android")))))]
pub fn spawn_detached_daemon_with_readiness(
    _exe: &std::path::Path,
    _data_dir: &std::path::Path,
) -> std::io::Result<DaemonReadiness> {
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
