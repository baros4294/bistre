//! Lifecycle-coupled child process wrapper and OS containment guard (`ADR-0010`).

#[cfg(windows)]
#[path = "contained_child_win32.rs"]
mod contained_child_win32;

use std::process::ExitStatus;
#[cfg(not(windows))]
use std::process::Stdio;
#[cfg(any(unix, windows))]
use std::sync::Arc;
#[cfg(unix)]
use std::sync::atomic::{AtomicBool, Ordering};

#[cfg(unix)]
use bistre_crypto::containment::UnixProcessGroupGuard;
#[cfg(windows)]
use bistre_crypto::containment::{KillOnCloseJob, SpawnedWindowsChild};
use tokio::process::Command;

#[cfg(windows)]
pub use tokio::fs::{File as ContainedStderr, File as ContainedStdin, File as ContainedStdout};
#[cfg(not(windows))]
pub use tokio::process::{
    ChildStderr as ContainedStderr, ChildStdin as ContainedStdin, ChildStdout as ContainedStdout,
};

/// Explicit stdio piping configuration (`[stdin, stdout, stderr]`) for [`spawn_contained_with_stdio`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ContainedStdioConfig(pub [bool; 3]);

impl ContainedStdioConfig {
    pub const PIPED_OUTPUT: Self = Self([false, true, true]);
    pub const ALL_PIPED: Self = Self([true, true, true]);
}

/// Contained child process coupled to [`ChildContainment`].
#[derive(Debug)]
pub struct ContainedChild {
    pub stdin: Option<ContainedStdin>,
    pub stdout: Option<ContainedStdout>,
    pub stderr: Option<ContainedStderr>,
    #[cfg(windows)]
    inner: Arc<SpawnedWindowsChild>,
    #[cfg(not(windows))]
    inner: tokio::process::Child,
    #[cfg(unix)]
    armed: Arc<AtomicBool>,
}

impl ContainedChild {
    pub fn id(&self) -> Option<u32> {
        self.inner.id()
    }

    pub fn try_wait(&mut self) -> std::io::Result<Option<ExitStatus>> {
        let res = self.inner.try_wait()?;
        #[cfg(unix)]
        if res.is_some() {
            self.armed.store(false, Ordering::Release);
        }
        Ok(res)
    }

    pub async fn wait(&mut self) -> std::io::Result<ExitStatus> {
        #[cfg(windows)]
        return contained_child_win32::wait(&self.inner).await;
        #[cfg(not(windows))]
        {
            let res = self.inner.wait().await;
            #[cfg(unix)]
            if res.is_ok() {
                self.armed.store(false, Ordering::Release);
            }
            res
        }
    }

    pub fn start_kill(&mut self) -> std::io::Result<()> {
        self.inner.start_kill()
    }

    pub async fn kill(&mut self) -> std::io::Result<()> {
        #[cfg(windows)]
        return contained_child_win32::kill(&self.inner).await;
        #[cfg(not(windows))]
        {
            let res = self.inner.kill().await;
            #[cfg(unix)]
            if res.is_ok() {
                self.armed.store(false, Ordering::Release);
            }
            res
        }
    }
}

/// Lifetime guard returned with every contained child (Windows `KillOnCloseJob`; Unix
/// lifecycle-coupled process-group guard backed by Linux `pidfd_open`).
#[derive(Debug, Default)]
pub struct ChildContainment {
    #[cfg(windows)]
    job: Option<KillOnCloseJob>,
    #[cfg(unix)]
    pg_guard: Option<UnixProcessGroupGuard>,
}

impl ChildContainment {
    pub fn kill_tree(&self) -> bool {
        #[cfg(windows)]
        return self.job.as_ref().is_some_and(KillOnCloseJob::terminate);
        #[cfg(unix)]
        return self
            .pg_guard
            .as_ref()
            .is_some_and(UnixProcessGroupGuard::kill_tree);
        #[cfg(not(any(windows, unix)))]
        false
    }

    #[cfg(unix)]
    pub fn is_armed(&self) -> bool {
        self.pg_guard
            .as_ref()
            .is_some_and(UnixProcessGroupGuard::is_armed)
    }

    #[cfg(target_os = "linux")]
    pub fn has_pidfd(&self) -> bool {
        self.pg_guard
            .as_ref()
            .is_some_and(UnixProcessGroupGuard::has_pidfd)
    }
}

/// Spawns `cmd` with OS containment (preserving caller-configured stdio on Unix, null stdio on Windows).
pub fn spawn_contained(cmd: &mut Command) -> std::io::Result<(ContainedChild, ChildContainment)> {
    #[cfg(windows)]
    return spawn_contained_with_stdio(cmd, ContainedStdioConfig([false, false, false]));
    #[cfg(not(windows))]
    {
        #[expect(
            clippy::disallowed_methods,
            reason = "Single audited spawn site that applies lifecycle-coupled Unix containment."
        )]
        let mut raw = cmd.spawn()?;
        #[cfg(unix)]
        let armed = Arc::new(AtomicBool::new(true));
        #[cfg(unix)]
        let pg_guard = raw
            .id()
            .map(|p| UnixProcessGroupGuard::new(p, Arc::clone(&armed)));
        Ok((
            ContainedChild {
                stdin: raw.stdin.take(),
                stdout: raw.stdout.take(),
                stderr: raw.stderr.take(),
                inner: raw,
                #[cfg(unix)]
                armed,
            },
            ChildContainment {
                #[cfg(unix)]
                pg_guard,
            },
        ))
    }
}

/// Spawns `cmd` with explicit stdio piping and OS containment.
pub fn spawn_contained_with_stdio(
    cmd: &mut Command,
    io_cfg: ContainedStdioConfig,
) -> std::io::Result<(ContainedChild, ChildContainment)> {
    #[cfg(windows)]
    return contained_child_win32::spawn(cmd, io_cfg);
    #[cfg(not(windows))]
    {
        let io = |p| if p { Stdio::piped() } else { Stdio::null() };
        cmd.stdin(io(io_cfg.0[0]))
            .stdout(io(io_cfg.0[1]))
            .stderr(io(io_cfg.0[2]));
        spawn_contained(cmd)
    }
}
