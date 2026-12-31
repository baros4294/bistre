//! Windows-only contained spawn and detached spawn helpers (`ADR-0010`).

#![cfg(windows)]

use std::os::windows::io::OwnedHandle;
use std::process::{ChildStderr, ChildStdin, ChildStdout};
use std::sync::Arc;

use bistre_crypto::containment::{KillOnCloseJob, spawn_contained_windows_process};
use tokio::process::Command;

use crate::platform::contained_child::{
    ChildContainment, ContainedChild, ContainedStderr, ContainedStdin, ContainedStdioConfig,
    ContainedStdout,
};
use crate::platform::process_util::{CREATE_NO_WINDOW, spawn_detached_cmd};

/// Spawns `cmd` with explicit stdio piping and OS containment.
pub fn spawn_contained_with_stdio(
    cmd: &mut Command,
    io_cfg: ContainedStdioConfig,
) -> std::io::Result<(ContainedChild, ChildContainment)> {
    let job = KillOnCloseJob::new()
        .ok_or_else(|| std::io::Error::other("kill-on-close job object creation failed"))?;
    let mut spawned =
        spawn_contained_windows_process(cmd.as_std(), io_cfg.0, CREATE_NO_WINDOW, &job)?;
    let stdin = spawned
        .stdin
        .take()
        .map(|f| ContainedStdin::from_std(ChildStdin::from(OwnedHandle::from(f))))
        .transpose()?;
    let stdout = spawned
        .stdout
        .take()
        .map(|f| ContainedStdout::from_std(ChildStdout::from(OwnedHandle::from(f))))
        .transpose()?;
    let stderr = spawned
        .stderr
        .take()
        .map(|f| ContainedStderr::from_std(ChildStderr::from(OwnedHandle::from(f))))
        .transpose()?;
    let child = ContainedChild {
        stdin,
        stdout,
        stderr,
        inner: Arc::new(spawned),
    };
    Ok((child, ChildContainment { job }))
}

/// Win32 `CREATE_NEW_PROCESS_GROUP`: a console Ctrl+C in the app never reaches the child.
const CREATE_NEW_PROCESS_GROUP: u32 = 0x0000_0200;
/// Win32 `CREATE_BREAKAWAY_FROM_JOB`: the child leaves a job the app itself was started in.
const CREATE_BREAKAWAY_FROM_JOB: u32 = 0x0100_0000;

pub(crate) fn spawn_detached_platform(build: impl Fn() -> Command) -> std::io::Result<()> {
    let mut cmd = build();
    cmd.creation_flags(CREATE_NO_WINDOW | CREATE_NEW_PROCESS_GROUP | CREATE_BREAKAWAY_FROM_JOB);
    if spawn_detached_cmd(cmd).is_ok() {
        return Ok(());
    }
    let mut cmd = build();
    cmd.creation_flags(CREATE_NO_WINDOW | CREATE_NEW_PROCESS_GROUP);
    spawn_detached_cmd(cmd)
}
