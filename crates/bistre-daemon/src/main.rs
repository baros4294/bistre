//! Resident Desktop Background Daemon for Bistre (ADR-0003, ADR-0013).
//!
//! Features:
//! - Survives Flutter window close while active agent runs or enabled cron jobs remain in flight,
//!   exiting cleanly once idle when launched in active-scoped mode (`--active-scoped`).
//! - Acquires run-scoped OS sleep inhibition (`Win32 PowerCreateRequest` on Windows; `systemd-logind`
//!   on Linux) and delivers OS suspend/resume notifications straight to `bistre-core`.
//! - Serves deterministic per-`data_dir` local IPC over Windows Named Pipe or Linux Unix Domain Socket
//!   with lossless `resume_after_cursor` event replay.

mod cli;
#[cfg(target_os = "linux")]
mod dbus_conn;
#[cfg(target_os = "linux")]
mod dbus_wire;
mod housekeeping;
mod ipc_server;
mod log_init;
#[cfg(any(target_os = "linux", test))]
mod power_linux;
#[cfg(any(windows, test))]
mod power_win32;
mod resident;
#[cfg(any(windows, test))]
mod shutdown_win32;
mod tray_config;
#[cfg(target_os = "linux")]
mod tray_linux;
#[cfg(target_os = "linux")]
mod tray_sni_dbus;

use std::path::Path;
use std::process::ExitCode;
use std::sync::Arc;
use std::time::Duration;

use bistre_core::InProcessEngine;
use bistre_core::task_spawn::spawn_blocking_erased;
use bistre_daemon::daemon_launch::WriterLock;
use bistre_platform::power::PowerGuardBackend;
use cli::{cli_fail, cli_out, parse_cli, seed_synthetic_chats};
use ipc_server::stop_running_daemon;
use resident::{run_resident, shutdown_unlock};

#[cfg(test)]
pub(crate) use resident::WIN32_ENDSESSION_BUDGET;
pub(crate) use resident::{NORMAL_WAL_RESERVE, ShutdownBudget};

async fn bootstrap_daemon(data_dir: &Path) -> Result<(WriterLock, Arc<InProcessEngine>), ExitCode> {
    let dir_for_lock = data_dir.to_path_buf();
    let lock = spawn_blocking_erased(move || {
        let lock = match WriterLock::try_acquire(&dir_for_lock) {
            Ok(Some(lock)) => lock,
            Ok(None) => {
                tracing::error!("diag.runtime.already_running");
                return Err(ExitCode::from(2));
            }
            Err(err) => {
                tracing::error!(diagnostic = %err, "single-instance lock unavailable");
                return Err(ExitCode::FAILURE);
            }
        };
        if let Err(err) = bistre_core::data_wipe::run_pending(&dir_for_lock) {
            tracing::error!(diagnostic = %err, "pending data wipe failed");
            return Err(ExitCode::FAILURE);
        }
        Ok(lock)
    })
    .await
    .map_err(|err| {
        tracing::error!(error = %err, "daemon bootstrap lock task failed");
        ExitCode::FAILURE
    })??;
    let vault_key = bistre_core::vault_key::resolve_vault_key(data_dir).await;
    let dir_for_open = data_dir.to_path_buf();
    let engine = spawn_blocking_erased(move || {
        InProcessEngine::open_with_power_guard(&dir_for_open, platform_power_backend(), vault_key)
    })
    .await
    .map_err(|err| {
        tracing::error!(error = %err, "engine bootstrap task failed");
        ExitCode::FAILURE
    })?
    .map_err(|err| {
        tracing::error!(diagnostic = %err, "engine bootstrap failed");
        ExitCode::FAILURE
    })?;
    engine.power_coordinator().set_daemon_connected(true);
    Ok((lock, engine))
}

pub(crate) async fn wait_for_os_shutdown_signal() {
    #[cfg(windows)]
    shutdown_win32::wait_for_windows_console_signal().await;
    #[cfg(unix)]
    {
        use tokio::signal::unix::{SignalKind, signal};
        let wait_sig = |kind, name: &'static str| async move {
            match signal(kind) {
                Ok(mut s) => {
                    let ended = s.recv().await.is_none();
                    tracing::info!(ended, "{name} received");
                }
                Err(err) => {
                    tracing::warn!(error = %err, "failed to install {name} handler");
                    std::future::pending::<()>().await;
                }
            }
        };
        tokio::select! {
            () = wait_sig(SignalKind::terminate(), "SIGTERM") => {}
            () = wait_sig(SignalKind::interrupt(), "SIGINT") => {}
        }
    }
}

// `(worker_threads, max_blocking_threads, blocking_keep_alive)`: 2 workers, capped blocking pool,
// and 2 s idle reclaim so startup bursts exit before 10 s idle.
const DAEMON_RUNTIME_LIMITS: (usize, usize, Duration) = (2, 8, Duration::from_secs(2));
// Match Android's proven 1 MiB stack cap for InProcessEngine + SQLite instead of Linux's 2 MiB default.
const DAEMON_THREAD_STACK_BYTES: usize = 1024 * 1024;

fn build_daemon_runtime() -> std::io::Result<tokio::runtime::Runtime> {
    tokio::runtime::Builder::new_multi_thread()
        .worker_threads(DAEMON_RUNTIME_LIMITS.0)
        .max_blocking_threads(DAEMON_RUNTIME_LIMITS.1)
        .thread_keep_alive(DAEMON_RUNTIME_LIMITS.2)
        .thread_stack_size(DAEMON_THREAD_STACK_BYTES)
        .thread_name("bistre-daemon-rt")
        .enable_all()
        .build()
}

fn main() -> ExitCode {
    bistre_crypto::tune_process_allocator();
    match build_daemon_runtime() {
        Ok(rt) => {
            let fut: std::pin::Pin<Box<dyn Future<Output = Result<ExitCode, ExitCode>>>> =
                Box::pin(run_main());
            match rt.block_on(fut) {
                Ok(code) | Err(code) => code,
            }
        }
        Err(err) => cli_fail(&format!("error: runtime init failed ({err})"), 1),
    }
}

async fn run_main() -> Result<ExitCode, ExitCode> {
    bistre_platform::diag_log::install_redacted_panic_hook();
    let mut cli = parse_cli()?;
    let ready_notifier = cli.take_ready_notifier();
    log_init::init_stderr_tracing(bistre_protocol::rust_log_level_from_env());
    if cli.stop {
        drop(ready_notifier);
        return Ok(stop_running_daemon(&cli.data_dir).await);
    }
    let (lock, engine) = bootstrap_daemon(&cli.data_dir).await?;
    if cli.seed_synthetic > 0 {
        drop(ready_notifier);
        let (eng, count) = (Arc::clone(&engine), cli.seed_synthetic);
        let seeded = spawn_blocking_erased(move || seed_synthetic_chats(&eng, count)).await;
        shutdown_unlock(&engine, lock).await;
        match seeded {
            Ok(Ok(())) => return Ok(ExitCode::SUCCESS),
            Ok(Err(err)) => tracing::error!(key = err.key.as_key(), "synthetic seed failed"),
            Err(err) => tracing::error!(error = %err, "synthetic seed task failed"),
        }
        return Ok(ExitCode::FAILURE);
    }
    if cli.health_check {
        drop(ready_notifier);
        let outcome = match engine.health().await {
            Ok(snap) => match serde_json::to_string(&snap) {
                Ok(json) => cli_out(&json),
                Err(err) => {
                    tracing::error!(error = %err, "health snapshot serialization failed");
                    ExitCode::FAILURE
                }
            },
            Err(err) => {
                tracing::error!(diagnostic = %err, "health check failed");
                ExitCode::FAILURE
            }
        };
        shutdown_unlock(&engine, lock).await;
        return Ok(outcome);
    }
    Ok(run_resident(cli, lock, engine, ready_notifier).await)
}

fn platform_power_backend() -> Arc<dyn PowerGuardBackend> {
    #[cfg(windows)]
    return power_win32::Win32PowerGuard::new();
    #[cfg(target_os = "linux")]
    power_linux::LinuxPowerGuard::new()
}

#[cfg(target_os = "linux")]
pub(crate) use ipc_server::race_stop;

#[cfg(test)]
#[path = "main_tests.rs"]
mod tests;
