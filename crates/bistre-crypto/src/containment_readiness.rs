//! Pure-safe daemon readiness outcome types, wait loop, and platform dispatch wrappers.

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

/// Parent-side OS readiness channel for a detached Unix `bistre-daemon` launch.
#[cfg(all(unix, not(target_os = "android")))]
#[derive(Debug)]
pub struct DaemonReadiness {
    read_fd: std::os::fd::OwnedFd,
}

#[cfg(all(unix, not(target_os = "android")))]
impl DaemonReadiness {
    pub(super) fn from_read_fd(read_fd: std::os::fd::OwnedFd) -> Self {
        Self { read_fd }
    }

    /// Extracts the non-blocking `O_CLOEXEC` read end for async reactor integration (`AsyncFd`).
    pub fn into_read_fd(self) -> std::os::fd::OwnedFd {
        self.read_fd
    }

    /// Synchronously waits up to `timeout` for the daemon to signal readiness or exit.
    pub fn wait_timeout(&self, timeout: std::time::Duration) -> DaemonReadinessOutcome {
        let deadline = std::time::Instant::now() + timeout;
        loop {
            match super::try_read_readiness_byte(&self.read_fd) {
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
            match super::poll_readiness_fd(&self.read_fd, ms) {
                super::PollStep::Ready => {}
                super::PollStep::TimedOut => return DaemonReadinessOutcome::TimedOut,
                super::PollStep::Error => return DaemonReadinessOutcome::ExitedEarly,
            }
        }
    }
}

/// Launches `bistre-daemon --active-scoped --data-dir <data_dir>` detached on Unix desktop.
#[cfg(all(unix, not(target_os = "android")))]
pub fn spawn_detached_daemon(
    exe: &std::path::Path,
    data_dir: &std::path::Path,
) -> std::io::Result<()> {
    super::spawn_detached_daemon_unix(exe, data_dir, false).map(|_| ())
}

/// Launches `bistre-daemon` detached on Unix desktop with an inherited readiness pipe (`--ready-fd 3`).
#[cfg(all(unix, not(target_os = "android")))]
pub fn spawn_detached_daemon_with_readiness(
    exe: &std::path::Path,
    data_dir: &std::path::Path,
) -> std::io::Result<DaemonReadiness> {
    super::spawn_detached_daemon_unix(exe, data_dir, true)?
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
