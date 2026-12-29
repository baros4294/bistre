//! Audited POSIX `posix_spawn`, detached daemon launch, and readiness pipe shims (`ADR-0003`, `ADR-0010`).

#[cfg(all(unix, not(target_os = "android")))]
use std::path::{Component, Path};

#[cfg(all(unix, not(target_os = "android")))]
use super::DaemonReadiness;

#[cfg(all(unix, not(target_os = "android")))]
pub(super) struct PosixSpawnFileActions {
    raw: libc::posix_spawn_file_actions_t,
}

#[cfg(all(unix, not(target_os = "android")))]
impl PosixSpawnFileActions {
    pub(super) fn new() -> std::io::Result<Self> {
        // SAFETY: `posix_spawn_file_actions_init` initializes `raw`; destroyed in `Drop`.
        let mut raw: libc::posix_spawn_file_actions_t = unsafe { core::mem::zeroed() };
        // SAFETY: `raw` is valid aligned storage for `posix_spawn_file_actions_t`.
        let rc = unsafe { libc::posix_spawn_file_actions_init(&raw mut raw) };
        if rc != 0 {
            return Err(std::io::Error::from_raw_os_error(rc));
        }
        Ok(Self { raw })
    }

    pub(super) fn add_open(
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

    pub(super) fn add_dup2(&mut self, fd: libc::c_int, new_fd: libc::c_int) -> std::io::Result<()> {
        // SAFETY: `self.raw` is initialized and `fd`/`new_fd` are file descriptor numbers.
        let rc = unsafe { libc::posix_spawn_file_actions_adddup2(&raw mut self.raw, fd, new_fd) };
        if rc != 0 {
            return Err(std::io::Error::from_raw_os_error(rc));
        }
        Ok(())
    }

    pub(super) fn as_ptr(&self) -> *const libc::posix_spawn_file_actions_t {
        &raw const self.raw
    }
}

#[cfg(all(unix, not(target_os = "android")))]
impl Drop for PosixSpawnFileActions {
    fn drop(&mut self) {
        // SAFETY: `self.raw` was initialized by `posix_spawn_file_actions_init` in `Self::new`.
        let rc = unsafe { libc::posix_spawn_file_actions_destroy(&raw mut self.raw) };
        debug_assert_eq!(rc, 0);
    }
}

#[cfg(all(unix, any(not(target_os = "android"), test)))]
pub(super) struct PosixSpawnAttr {
    raw: libc::posix_spawnattr_t,
}

#[cfg(all(unix, any(not(target_os = "android"), test)))]
impl PosixSpawnAttr {
    pub(super) fn new() -> std::io::Result<Self> {
        // SAFETY: `posix_spawnattr_init` initializes `raw`; destroyed in `Drop`.
        let mut raw: libc::posix_spawnattr_t = unsafe { core::mem::zeroed() };
        // SAFETY: `raw` is valid aligned storage for `posix_spawnattr_t`.
        let rc = unsafe { libc::posix_spawnattr_init(&raw mut raw) };
        if rc != 0 {
            return Err(std::io::Error::from_raw_os_error(rc));
        }
        Ok(Self { raw })
    }

    pub(super) fn set_new_process_group(&mut self) -> std::io::Result<()> {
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

    pub(super) fn as_ptr(&self) -> *const libc::posix_spawnattr_t {
        &raw const self.raw
    }
}

#[cfg(all(unix, any(not(target_os = "android"), test)))]
impl Drop for PosixSpawnAttr {
    fn drop(&mut self) {
        // SAFETY: `self.raw` was initialized by `posix_spawnattr_init` in `Self::new`.
        let rc = unsafe { libc::posix_spawnattr_destroy(&raw mut self.raw) };
        debug_assert_eq!(rc, 0);
    }
}

#[cfg(all(unix, not(target_os = "android")))]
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

#[cfg(all(unix, not(target_os = "android")))]
pub(super) enum PollStep {
    Ready,
    TimedOut,
    Error,
}

#[cfg(all(unix, not(target_os = "android")))]
pub(super) fn poll_readiness_fd(fd: &std::os::fd::OwnedFd, timeout_ms: libc::c_int) -> PollStep {
    use std::os::fd::AsRawFd;
    let mut pfd = libc::pollfd {
        fd: fd.as_raw_fd(),
        events: libc::POLLIN,
        revents: 0,
    };
    // SAFETY: `pfd` points to a single valid `pollfd` for the owned `fd`.
    let rc = unsafe { libc::poll(&raw mut pfd, 1, timeout_ms) };
    if rc == 0 {
        return PollStep::TimedOut;
    }
    if rc < 0 {
        if std::io::Error::last_os_error().raw_os_error() == Some(libc::EINTR) {
            return PollStep::Ready;
        }
        return PollStep::Error;
    }
    if (pfd.revents & libc::POLLNVAL) != 0 {
        return PollStep::Error;
    }
    PollStep::Ready
}

#[cfg(all(unix, not(target_os = "android")))]
pub(super) fn try_read_readiness_byte(fd: &std::os::fd::OwnedFd) -> std::io::Result<Option<bool>> {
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
        // SAFETY: `bistre-daemon` exclusively owns this inherited `--ready-fd` descriptor.
        let owned = unsafe { std::os::fd::OwnedFd::from_raw_fd(fd) };
        // SAFETY: `fd` is an open inherited readiness descriptor; mark `FD_CLOEXEC` or fail closed.
        let set_rc = unsafe { libc::fcntl(fd, libc::F_SETFD, flags | libc::FD_CLOEXEC) };
        if set_rc != 0 {
            drop(owned);
            return Self { fd: None };
        }
        Self { fd: Some(owned) }
    }

    /// Signals readiness to the parent launcher and closes the inherited pipe FD.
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
fn validate_daemon_spawn_paths(exe: &Path, data_dir: &Path) -> std::io::Result<()> {
    if exe.as_os_str().is_empty() || !exe.is_absolute() {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidInput,
            "daemon executable path must be absolute",
        ));
    }
    if data_dir.as_os_str().is_empty() {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidInput,
            "daemon data_dir must not be empty",
        ));
    }
    for path in [exe, data_dir] {
        if path
            .components()
            .any(|comp| matches!(comp, Component::ParentDir))
        {
            return Err(std::io::Error::new(
                std::io::ErrorKind::PermissionDenied,
                "daemon spawn path traversal rejected",
            ));
        }
    }
    Ok(())
}

#[cfg(all(unix, not(target_os = "android")))]
pub(super) fn spawn_detached_daemon_unix(
    exe: &Path,
    data_dir: &Path,
    with_readiness: bool,
) -> std::io::Result<Option<DaemonReadiness>> {
    use std::os::fd::AsRawFd;
    validate_daemon_spawn_paths(exe, data_dir)?;
    let pipe = if with_readiness {
        Some(create_unix_readiness_pipe()?)
    } else {
        None
    };
    let ready_arg = with_readiness.then_some(DAEMON_READY_FD);
    let (argv_strs, dev_null) =
        crate::daemon_env::build_unix_detached_argv(exe, data_dir, ready_arg)?;
    let path_ptr = argv_strs
        .first()
        .ok_or_else(|| std::io::Error::new(std::io::ErrorKind::InvalidInput, "empty daemon argv"))?
        .as_ptr();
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
        DaemonReadiness::from_read_fd(read_fd)
    }))
}
