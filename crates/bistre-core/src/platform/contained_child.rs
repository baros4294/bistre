//! Lifecycle-coupled child process wrapper and OS containment guard (`ADR-0010`).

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
use bistre_crypto::containment::{
    KillOnCloseJob, SpawnedWindowsChild, spawn_contained_windows_process,
};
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
        {
            let child = Arc::clone(&self.inner);
            tokio::task::spawn_blocking(move || child.wait_blocking())
                .await
                .map_err(|_| std::io::Error::other("windows child wait task aborted"))?
        }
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
        {
            self.inner.start_kill()?;
            self.wait().await.map(drop)
        }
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
        {
            self.job.as_ref().is_some_and(KillOnCloseJob::terminate)
        }
        #[cfg(unix)]
        {
            self.pg_guard
                .as_ref()
                .is_some_and(UnixProcessGroupGuard::kill_tree)
        }
        #[cfg(not(any(windows, unix)))]
        {
            false
        }
    }
}

#[cfg(test)]
impl ChildContainment {
    #[cfg(windows)]
    pub(crate) fn holds(&self, child: &ContainedChild) -> bool {
        self.job
            .as_ref()
            .zip(child.inner.raw_handle())
            .is_some_and(|(j, h)| j.contains(h.expose_provenance()))
    }

    #[cfg(unix)]
    pub(crate) fn is_armed(&self) -> bool {
        self.pg_guard
            .as_ref()
            .is_some_and(UnixProcessGroupGuard::is_armed)
    }

    #[cfg(target_os = "linux")]
    pub(crate) fn has_pidfd(&self) -> bool {
        self.pg_guard
            .as_ref()
            .is_some_and(UnixProcessGroupGuard::has_pidfd)
    }
}

/// Spawns `cmd` with OS containment (preserving caller-configured stdio on Unix, null stdio on Windows).
pub fn spawn_contained(cmd: &mut Command) -> std::io::Result<(ContainedChild, ChildContainment)> {
    #[cfg(windows)]
    {
        spawn_contained_with_stdio(cmd, ContainedStdioConfig([false, false, false]))
    }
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
#[cfg(windows)]
pub fn spawn_contained_with_stdio(
    cmd: &mut Command,
    io_cfg: ContainedStdioConfig,
) -> std::io::Result<(ContainedChild, ChildContainment)> {
    let job = KillOnCloseJob::new();
    let (mut spawned, assigned) = spawn_contained_windows_process(
        cmd.as_std(),
        io_cfg.0,
        crate::process_util::CREATE_NO_WINDOW,
        job.as_ref(),
    )?;
    if !assigned {
        tracing::warn!("child process could not join a kill-on-close job object");
    }
    let child = ContainedChild {
        stdin: spawned.stdin.take().map(tokio::fs::File::from_std),
        stdout: spawned.stdout.take().map(tokio::fs::File::from_std),
        stderr: spawned.stderr.take().map(tokio::fs::File::from_std),
        inner: Arc::new(spawned),
    };
    Ok((
        child,
        ChildContainment {
            job: assigned.then_some(job).flatten(),
        },
    ))
}

/// Spawns `cmd` with explicit stdio piping and OS containment.
#[cfg(not(windows))]
pub fn spawn_contained_with_stdio(
    cmd: &mut Command,
    io_cfg: ContainedStdioConfig,
) -> std::io::Result<(ContainedChild, ChildContainment)> {
    let io = |p| if p { Stdio::piped() } else { Stdio::null() };
    cmd.stdin(io(io_cfg.0[0]))
        .stdout(io(io_cfg.0[1]))
        .stderr(io(io_cfg.0[2]));
    spawn_contained(cmd)
}
