//! Windows-only `ContainedChild` and `ChildContainment` implementation (`ADR-0010`).

use std::process::ExitStatus;
use std::sync::Arc;

use bistre_crypto::containment::{
    KillOnCloseJob, SpawnedWindowsChild, spawn_contained_windows_process,
};
use tokio::process::Command;

use super::{ChildContainment, ContainedChild, ContainedStdioConfig};

pub(super) async fn wait(inner: &Arc<SpawnedWindowsChild>) -> std::io::Result<ExitStatus> {
    let child = Arc::clone(inner);
    tokio::task::spawn_blocking(move || child.wait_blocking())
        .await
        .map_err(|_| std::io::Error::other("windows child wait task aborted"))?
}

pub(super) async fn kill(inner: &Arc<SpawnedWindowsChild>) -> std::io::Result<()> {
    inner.start_kill()?;
    wait(inner).await.map(drop)
}

impl ChildContainment {
    pub fn holds(&self, child: &ContainedChild) -> bool {
        self.job
            .as_ref()
            .zip(child.inner.raw_handle())
            .is_some_and(|(j, h)| j.contains(h.expose_provenance()))
    }
}

pub(super) fn spawn(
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
    let containment = ChildContainment {
        job: assigned.then_some(job).flatten(),
    };
    Ok((child, containment))
}
