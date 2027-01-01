//! Local IPC listener and graceful connection-drain loop for `bistre-daemon` (`D5-5`).

use std::future::Future;
use std::path::Path;
use std::process::ExitCode;
use std::sync::Arc;
use std::time::Duration;

use bistre_core::InProcessEngine;
use bistre_daemon::daemon_launch::{PollBackoff, wait_for_daemon_stop};
use bistre_daemon::daemon_serve::{AttachedApps, serve_ipc_connection_with_shutdown};
use bistre_ipc_client::client::{daemon_ipc_endpoint, probe_daemon_alive, request_daemon_shutdown};
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};
use tokio::sync::{oneshot, watch};

/// Concurrent IPC connections; further clients wait for a slot.
const MAX_IPC_CONNECTIONS: usize = 64;

/// Bounded grace period to drain in-flight RPCs after closing the listener (`D5-5`).
pub(crate) const IPC_DRAIN_GRACE: Duration = Duration::from_secs(5);

/// Sends an authenticated local IPC `daemon_shutdown` RPC and waits for the daemon to exit cleanly.
pub(crate) async fn stop_running_daemon(data_dir: &Path) -> ExitCode {
    let endpoint = daemon_ipc_endpoint(data_dir);
    if !probe_daemon_alive(&endpoint).await {
        tracing::info!(endpoint = %endpoint, "no running daemon found for --stop");
        return ExitCode::SUCCESS;
    }
    if let Err(err) = request_daemon_shutdown(&endpoint).await {
        tracing::error!(diagnostic = %err, "graceful daemon --stop RPC failed");
        return ExitCode::FAILURE;
    }
    let limit = IPC_DRAIN_GRACE + crate::NORMAL_WAL_RESERVE;
    if wait_for_daemon_stop(&endpoint, Some(data_dir), PollBackoff::SHUTDOWN, limit).await {
        tracing::info!("daemon stopped cleanly");
        return ExitCode::SUCCESS;
    }
    tracing::error!("daemon did not exit within --stop grace window");
    ExitCode::FAILURE
}

/// Removes a leftover Unix socket path ONLY if it is a socket (`S_ISSOCK`).
#[cfg(unix)]
pub(crate) fn remove_stale_socket(path: &Path) {
    if let Err(err) = bistre_ipc_client::client::remove_unix_socket_if_socket(path) {
        tracing::warn!(
            key = err.key.as_key(),
            "stale IPC socket could not be removed"
        );
    }
}

fn signal_ready(tx: oneshot::Sender<()>) {
    if tx.send(()).is_err() {
        tracing::debug!("IPC readiness waiter dropped");
    }
}

struct IpcServerContext {
    engine: Arc<InProcessEngine>,
    apps: Arc<AttachedApps>,
    shutdown_notify: Arc<watch::Sender<bool>>,
}

fn spawn_connection<S>(ctx: &IpcServerContext, stream: S, slot: tokio::sync::OwnedSemaphorePermit)
where
    S: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin + Send + 'static,
{
    let (eng, apps, trig, conn_stop) = (
        Arc::clone(&ctx.engine),
        Arc::clone(&ctx.apps),
        Arc::clone(&ctx.shutdown_notify),
        ctx.shutdown_notify.subscribe(),
    );
    bistre_core::task_spawn::spawn_erased(async move {
        let _slot = slot;
        serve_ipc_connection_with_shutdown(
            eng.as_ref(),
            stream,
            &apps,
            Some(&trig),
            Some(conn_stop),
        )
        .await;
    });
}

pub(crate) trait StopSignal {
    fn is_stopped(&self) -> bool;
}

impl StopSignal for bool {
    fn is_stopped(&self) -> bool {
        *self
    }
}

impl StopSignal for Option<crate::ShutdownBudget> {
    fn is_stopped(&self) -> bool {
        self.is_some()
    }
}

#[inline(never)]
async fn wait_for_stop<S: StopSignal>(stop_rx: &mut watch::Receiver<S>) {
    let res = stop_rx.wait_for(StopSignal::is_stopped).await;
    tracing::debug!(closed = res.is_err(), "daemon stop signaled");
}

pub(crate) async fn race_stop<S: StopSignal, T>(
    stop_rx: &mut watch::Receiver<S>,
    fut: impl Future<Output = T>,
) -> Option<T> {
    if stop_rx.borrow().is_stopped() {
        return None;
    }
    tokio::select! {
        biased;
        () = wait_for_stop(stop_rx) => None,
        val = fut => Some(val),
    }
}

async fn acquire_slot_or_stop(
    slots: &Arc<tokio::sync::Semaphore>,
    stop_rx: &mut watch::Receiver<Option<crate::ShutdownBudget>>,
) -> Option<tokio::sync::OwnedSemaphorePermit> {
    if let Ok(slot) = race_stop(stop_rx, Arc::clone(slots).acquire_owned()).await? {
        Some(slot)
    } else {
        tracing::warn!("ipc connection semaphore closed");
        None
    }
}

async fn drain_ipc_slots(slots: &tokio::sync::Semaphore, budget: Duration) {
    let n = u32::try_from(MAX_IPC_CONNECTIONS).unwrap_or(64);
    if tokio::time::timeout(budget, slots.acquire_many(n))
        .await
        .is_err()
    {
        tracing::warn!("in-flight IPC connections exceeded drain grace deadline");
    }
}

async fn drain_from_watch(
    slots: &tokio::sync::Semaphore,
    stop_rx: &watch::Receiver<Option<crate::ShutdownBudget>>,
) {
    let budget = stop_rx
        .borrow()
        .unwrap_or_else(crate::ShutdownBudget::normal);
    drain_ipc_slots(slots, budget.ipc_drain_timeout()).await;
}

/// Spawns the local IPC server task, signaling `ready_rx` immediately after the listener binds.
pub(crate) fn spawn_ipc_server_task(
    engine: Arc<InProcessEngine>,
    endpoint: String,
    apps: Arc<AttachedApps>,
    shutdown_notify: Arc<watch::Sender<bool>>,
) -> (
    watch::Sender<Option<crate::ShutdownBudget>>,
    oneshot::Receiver<()>,
    bistre_core::task_spawn::ErasedJoinHandle<BistreResult<()>>,
) {
    let (ipc_stop_tx, ipc_stop_rx) = watch::channel(None);
    let (ready_tx, ready_rx) = oneshot::channel();
    let task = bistre_core::task_spawn::spawn_erased_value(async move {
        let ctx = IpcServerContext {
            engine,
            apps,
            shutdown_notify: Arc::clone(&shutdown_notify),
        };
        #[cfg(windows)]
        let outcome = serve_windows_named_pipe(&ctx, &endpoint, ipc_stop_rx, ready_tx).await;
        #[cfg(unix)]
        let outcome = serve_unix_domain_socket(&ctx, &endpoint, ipc_stop_rx, ready_tx).await;
        if let Err(ref err) = outcome {
            tracing::error!(diagnostic = %err, "local IPC server terminated");
            shutdown_notify.send_replace(true);
        }
        outcome
    });
    (ipc_stop_tx, ready_rx, task)
}

#[cfg(windows)]
async fn serve_windows_named_pipe(
    ctx: &IpcServerContext,
    endpoint: &str,
    mut stop_rx: watch::Receiver<Option<crate::ShutdownBudget>>,
    ready_tx: oneshot::Sender<()>,
) -> BistreResult<()> {
    use std::os::windows::io::AsHandle;
    use tokio::net::windows::named_pipe::ServerOptions;

    let slots = Arc::new(tokio::sync::Semaphore::new(MAX_IPC_CONNECTIONS));
    let mut backoff = AcceptBackoff::default();
    let mut security = bistre_crypto::pipe_identity::OwnerOnlyPipeSecurity::new()?;
    let mut options = ServerOptions::new();
    options
        .first_pipe_instance(true)
        .reject_remote_clients(true);
    let mut server = crate::power_win32::create_owner_only_pipe(&options, endpoint, &mut security)?;
    options.first_pipe_instance(false);
    signal_ready(ready_tx);
    while let Some(slot) = acquire_slot_or_stop(&slots, &mut stop_rx).await {
        let Some(res) = race_stop(&mut stop_rx, server.connect()).await else {
            drop(slot);
            break;
        };
        let slot = if res.is_ok() {
            backoff.failures = 0;
            Some(slot)
        } else {
            drop(slot);
            if !backoff.wait_or_stop(&mut stop_rx).await {
                break;
            }
            None
        };
        let Some(next) = create_owner_only_pipe_with_retry(
            &options,
            endpoint,
            &mut security,
            &mut backoff,
            &mut stop_rx,
        )
        .await?
        else {
            break;
        };
        let prev = std::mem::replace(&mut server, next);
        let Some(slot) = slot else {
            continue;
        };
        match bistre_crypto::pipe_identity::pipe_client_is_current_user(prev.as_handle()) {
            Ok(true) => spawn_connection(ctx, prev, slot),
            other => tracing::warn!(?other, "rejected Windows IPC connection"),
        }
    }
    drop(server);
    drain_from_watch(&slots, &stop_rx).await;
    Ok(())
}

#[cfg(unix)]
async fn serve_unix_domain_socket(
    ctx: &IpcServerContext,
    endpoint: &str,
    mut stop_rx: watch::Receiver<Option<crate::ShutdownBudget>>,
    ready_tx: oneshot::Sender<()>,
) -> BistreResult<()> {
    use tokio::net::UnixListener;

    let ep_prep = endpoint.to_owned();
    bistre_core::task_spawn::spawn_blocking_erased(move || {
        bistre_ipc_client::client::prepare_unix_socket_dir(&ep_prep)
    })
    .await
    .map_err(|_| BistreError::new(DiagnosticKey::DaemonUnavailable))??;
    let listener = UnixListener::bind(endpoint)
        .map_err(|_| BistreError::new(DiagnosticKey::DaemonUnavailable))?;
    let ep_perm = endpoint.to_owned();
    let perm_res = bistre_core::task_spawn::spawn_blocking_erased(move || {
        bistre_protocol::restrict_file_permissions(Path::new(&ep_perm))
    })
    .await;
    if !matches!(perm_res, Ok(Ok(()))) {
        drop(listener);
        let ep_clean = endpoint.to_owned();
        if let Err(err) = bistre_core::task_spawn::spawn_blocking_erased(move || {
            remove_stale_socket(Path::new(&ep_clean));
        })
        .await
        {
            tracing::warn!(%err, "failed to join stale socket cleanup task");
        }
        return Err(BistreError::new(DiagnosticKey::DaemonUnavailable));
    }
    signal_ready(ready_tx);
    let expected_uid = bistre_crypto::pipe_identity::current_uid();
    let slots = Arc::new(tokio::sync::Semaphore::new(MAX_IPC_CONNECTIONS));
    let mut backoff = AcceptBackoff::default();
    while let Some(slot) = acquire_slot_or_stop(&slots, &mut stop_rx).await {
        let Some(res) = race_stop(&mut stop_rx, listener.accept()).await else {
            drop(slot);
            break;
        };
        let Ok((stream, _)) = res else {
            drop(slot);
            if !backoff.wait_or_stop(&mut stop_rx).await {
                break;
            }
            continue;
        };
        backoff.failures = 0;
        if !stream.peer_cred().is_ok_and(|c| c.uid() == expected_uid) {
            tracing::warn!("rejected Unix IPC connection from unexpected UID");
            continue;
        }
        spawn_connection(ctx, stream, slot);
    }
    drop(listener);
    let ep_unlink = endpoint.to_owned();
    if let Err(err) = bistre_core::task_spawn::spawn_blocking_erased(move || {
        remove_stale_socket(Path::new(&ep_unlink));
    })
    .await
    {
        tracing::warn!(error = %err, "IPC socket unlink task failed");
    }
    drain_from_watch(&slots, &stop_rx).await;
    Ok(())
}

/// Exponential backoff (50 ms -> 2 s) after failed accepts, so a persistent error cannot spin.
#[derive(Debug, Default)]
struct AcceptBackoff {
    failures: u32,
}

impl AcceptBackoff {
    async fn wait_or_stop(
        &mut self,
        stop_rx: &mut watch::Receiver<Option<crate::ShutdownBudget>>,
    ) -> bool {
        self.failures = self.failures.saturating_add(1);
        let ms = 50_u64
            .saturating_mul(1_u64 << self.failures.min(6))
            .min(2_000);
        tracing::warn!(failures = self.failures, "IPC accept failed; backing off");
        let sleep = tokio::time::sleep(Duration::from_millis(ms));
        race_stop(stop_rx, sleep).await.is_some()
    }
}

/// Retries transient named-pipe instance creation failures with exponential backoff before
/// surfacing `DaemonUnavailable`, exiting immediately if `stop_rx` triggers.
#[cfg(windows)]
async fn create_owner_only_pipe_with_retry(
    options: &tokio::net::windows::named_pipe::ServerOptions,
    endpoint: &str,
    security: &mut bistre_crypto::pipe_identity::OwnerOnlyPipeSecurity,
    backoff: &mut AcceptBackoff,
    stop_rx: &mut watch::Receiver<Option<crate::ShutdownBudget>>,
) -> BistreResult<Option<tokio::net::windows::named_pipe::NamedPipeServer>> {
    for attempt in 0..=5_u32 {
        match crate::power_win32::create_owner_only_pipe(options, endpoint, security) {
            Ok(pipe) => return Ok(Some(pipe)),
            Err(err) if attempt == 5 => return Err(err),
            Err(_) if !backoff.wait_or_stop(stop_rx).await => return Ok(None),
            Err(_) => {}
        }
    }
    Err(BistreError::new(DiagnosticKey::DaemonUnavailable))
}

#[cfg(test)]
#[path = "ipc_server_tests.rs"]
mod tests;
