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
use bistre_crypto::containment::{KillOnCloseJob, SpawnedWindowsChild};
use tokio::process::Command;

pub use tokio::process::{
    ChildStderr as ContainedStderr, ChildStdin as ContainedStdin, ChildStdout as ContainedStdout,
};

/// Explicit stdio piping configuration (`[stdin, stdout, stderr]`) for [`spawn_contained_with_stdio`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ContainedStdioConfig(pub [bool; 3]);

impl ContainedStdioConfig {
    pub const NULL: Self = Self([false, false, false]);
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
    pub(crate) inner: Arc<SpawnedWindowsChild>,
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
        #[cfg(unix)]
        {
            if let Some(pid) = self.inner.id() {
                if !bistre_crypto::containment::observe_unix_child_exited(pid, false)? {
                    return Ok(None);
                }
                if self.armed.swap(false, Ordering::AcqRel) {
                    let _killed = bistre_crypto::containment::kill_process_group(pid);
                }
            }
            self.inner.try_wait()
        }
        #[cfg(not(unix))]
        {
            self.inner.try_wait()
        }
    }

    pub async fn wait(&mut self) -> std::io::Result<ExitStatus> {
        #[cfg(windows)]
        {
            let child = Arc::clone(&self.inner);
            bistre_runtime::task_spawn::spawn_blocking_erased(move || child.wait_blocking())
                .await
                .map_err(|_| std::io::Error::other("windows child wait task aborted"))?
        }
        #[cfg(unix)]
        {
            if let Some(pid) = self.inner.id() {
                let armed = Arc::clone(&self.armed);
                bistre_runtime::task_spawn::spawn_blocking_erased(move || {
                    if !armed.load(Ordering::Acquire) {
                        return Ok(true);
                    }
                    bistre_crypto::containment::observe_unix_child_exited(pid, true)
                })
                .await
                .map_err(|_| std::io::Error::other("unix child wait task aborted"))??;
                if self.armed.swap(false, Ordering::AcqRel) {
                    let _killed = bistre_crypto::containment::kill_process_group(pid);
                }
            }
            self.inner.wait().await
        }
        #[cfg(not(any(windows, unix)))]
        {
            self.inner.wait().await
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
        #[cfg(unix)]
        {
            if let Some(pid) = self.inner.id()
                && self.armed.swap(false, Ordering::AcqRel)
            {
                let _killed = bistre_crypto::containment::kill_process_group(pid);
            }
            self.inner.kill().await
        }
        #[cfg(not(any(windows, unix)))]
        {
            self.inner.kill().await
        }
    }
}

/// Lifetime guard returned with every contained child (Windows `KillOnCloseJob`; Unix
/// lifecycle-coupled process-group guard).
#[derive(Debug)]
pub struct ChildContainment {
    #[cfg(windows)]
    pub(crate) job: KillOnCloseJob,
    #[cfg(unix)]
    pg_guard: Option<UnixProcessGroupGuard>,
}

impl ChildContainment {
    pub fn kill_tree(&self) -> bool {
        #[cfg(windows)]
        {
            self.job.terminate()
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
        child
            .inner
            .raw_handle()
            .is_some_and(|h| self.job.contains(h.expose_provenance()))
    }

    #[cfg(unix)]
    pub(crate) fn is_armed(&self) -> bool {
        self.pg_guard
            .as_ref()
            .is_some_and(UnixProcessGroupGuard::is_armed)
    }
}

/// Spawns `cmd` with OS containment (preserving caller-configured stdio on Unix, null stdio on Windows).
pub fn spawn_contained(cmd: &mut Command) -> std::io::Result<(ContainedChild, ChildContainment)> {
    #[cfg(windows)]
    {
        spawn_contained_with_stdio(cmd, ContainedStdioConfig::NULL)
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

#[cfg(windows)]
pub use crate::process_win32::spawn_contained_with_stdio;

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
