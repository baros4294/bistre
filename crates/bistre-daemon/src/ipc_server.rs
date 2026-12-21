//! Local IPC listener and graceful connection-drain loop for `bistre-daemon` (`D5-5`, `A-033`).

use std::path::Path;
use std::process::ExitCode;
use std::sync::Arc;
use std::time::Duration;

use bistre_core::InProcessEngine;
use bistre_core::daemon_launch::WriterLock;
use bistre_core::daemon_serve::{AttachedApps, serve_ipc_connection_with_shutdown};
use bistre_core::ipc_client::{daemon_ipc_endpoint, probe_daemon_alive, request_daemon_shutdown};
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};
use tokio::sync::{oneshot, watch};

/// Concurrent IPC connections; further clients wait for a slot. A run's reply holds its
/// connection for the whole run, and each app holds one for its event stream.
const MAX_IPC_CONNECTIONS: usize = 64;

/// Bounded grace period to drain in-flight RPCs after closing the listener (`D5-5`).
pub(crate) const IPC_DRAIN_GRACE: Duration = Duration::from_secs(5);

/// Sends an authenticated local IPC `daemon_shutdown` RPC and waits up to [`IPC_DRAIN_GRACE`]
/// for the resident daemon to exit cleanly (`D5-5`).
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
    let deadline = tokio::time::Instant::now() + IPC_DRAIN_GRACE;
    let mut pause = Duration::from_millis(25);
    while tokio::time::Instant::now() < deadline {
        if !probe_daemon_alive(&endpoint).await {
            let dir = data_dir.to_path_buf();
            if matches!(
                tokio::task::spawn_blocking(move || WriterLock::try_acquire(&dir)).await,
                Ok(Ok(Some(_)))
            ) {
                tracing::info!("daemon stopped cleanly");
                return ExitCode::SUCCESS;
            }
        }
        tokio::time::sleep(pause).await;
        pause = (pause * 2).min(Duration::from_millis(250));
    }
    tracing::error!("daemon did not exit within --stop grace window");
    ExitCode::FAILURE
}

/// Removes a leftover Unix socket path ONLY if it is a socket (`S_ISSOCK`, `A-033`).
#[cfg(unix)]
pub(crate) fn remove_stale_socket(path: &Path) {
    if let Err(err) = bistre_core::ipc_client::remove_unix_socket_if_socket(path) {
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

fn spawn_connection<S>(
    engine: &Arc<InProcessEngine>,
    stream: S,
    apps: &Arc<AttachedApps>,
    shutdown_notify: &Arc<watch::Sender<bool>>,
    stop_rx: &watch::Receiver<bool>,
    slot: tokio::sync::OwnedSemaphorePermit,
) where
    S: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin + Send + 'static,
{
    let eng = Arc::clone(engine);
    let apps = Arc::clone(apps);
    let trig = Arc::clone(shutdown_notify);
    let conn_stop = stop_rx.clone();
    tokio::spawn(async move {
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

async fn drain_ipc_slots(slots: &tokio::sync::Semaphore) {
    let total = u32::try_from(MAX_IPC_CONNECTIONS).unwrap_or(64);
    if tokio::time::timeout(IPC_DRAIN_GRACE, slots.acquire_many(total))
        .await
        .is_err()
    {
        tracing::warn!("in-flight IPC connections exceeded drain grace deadline");
    }
}

/// Spawns the local IPC server task, signaling `ready_rx` immediately after the listener binds.
pub(crate) fn spawn_ipc_server_task(
    engine: Arc<InProcessEngine>,
    endpoint: String,
    apps: Arc<AttachedApps>,
    shutdown_notify: Arc<watch::Sender<bool>>,
) -> (
    watch::Sender<bool>,
    oneshot::Receiver<()>,
    tokio::task::JoinHandle<()>,
) {
    let (ipc_stop_tx, ipc_stop_rx) = watch::channel(false);
    let (ready_tx, ready_rx) = oneshot::channel();
    let task = tokio::spawn(async move {
        #[cfg(windows)]
        let outcome = serve_windows_named_pipe(
            engine,
            &endpoint,
            apps,
            Arc::clone(&shutdown_notify),
            ipc_stop_rx,
            ready_tx,
        )
        .await;
        #[cfg(unix)]
        let outcome = serve_unix_domain_socket(
            engine,
            &endpoint,
            apps,
            Arc::clone(&shutdown_notify),
            ipc_stop_rx,
            ready_tx,
        )
        .await;
        if let Err(err) = outcome {
            tracing::error!(diagnostic = %err, "local IPC server terminated");
            if shutdown_notify.send(true).is_err() {
                tracing::debug!("shutdown receiver already dropped");
            }
        }
    });
    (ipc_stop_tx, ready_rx, task)
}

#[cfg(windows)]
async fn serve_windows_named_pipe(
    engine: Arc<InProcessEngine>,
    endpoint: &str,
    apps: Arc<AttachedApps>,
    shutdown_notify: Arc<watch::Sender<bool>>,
    mut stop_rx: watch::Receiver<bool>,
    ready_tx: oneshot::Sender<()>,
) -> BistreResult<()> {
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
    loop {
        if *stop_rx.borrow() {
            break;
        }
        let connected_res = tokio::select! {
            res = server.connect() => Some(res),
            changed = stop_rx.changed() => {
                if changed.is_err() {
                    tracing::debug!("ipc stop watch closed");
                }
                None
            }
        };
        let Some(res) = connected_res else {
            break;
        };
        if res.is_err() {
            backoff.wait().await;
            server =
                create_owner_only_pipe_with_retry(&options, endpoint, &mut security, &mut backoff)
                    .await?;
            continue;
        }
        backoff.reset();
        let next =
            create_owner_only_pipe_with_retry(&options, endpoint, &mut security, &mut backoff)
                .await?;
        let connected = std::mem::replace(&mut server, next);
        let Ok(slot) = Arc::clone(&slots).acquire_owned().await else {
            return Err(BistreError::new(DiagnosticKey::DaemonUnavailable));
        };
        spawn_connection(&engine, connected, &apps, &shutdown_notify, &stop_rx, slot);
    }
    drop(server);
    drain_ipc_slots(&slots).await;
    Ok(())
}

#[cfg(unix)]
async fn serve_unix_domain_socket(
    engine: Arc<InProcessEngine>,
    endpoint: &str,
    apps: Arc<AttachedApps>,
    shutdown_notify: Arc<watch::Sender<bool>>,
    mut stop_rx: watch::Receiver<bool>,
    ready_tx: oneshot::Sender<()>,
) -> BistreResult<()> {
    use tokio::net::UnixListener;

    bistre_core::ipc_client::prepare_unix_socket_dir(endpoint)?;
    let listener = UnixListener::bind(endpoint)
        .map_err(|_| BistreError::new(DiagnosticKey::DaemonUnavailable))?;
    bistre_protocol::restrict_file_permissions(Path::new(endpoint))
        .map_err(|_| BistreError::new(DiagnosticKey::DaemonUnavailable))?;
    signal_ready(ready_tx);
    let expected_uid = bistre_crypto::pipe_identity::current_uid();
    let slots = Arc::new(tokio::sync::Semaphore::new(MAX_IPC_CONNECTIONS));
    let mut backoff = AcceptBackoff::default();
    loop {
        if *stop_rx.borrow() {
            break;
        }
        let accepted = tokio::select! {
            res = listener.accept() => Some(res),
            changed = stop_rx.changed() => {
                if changed.is_err() {
                    tracing::debug!("ipc stop watch closed");
                }
                None
            }
        };
        let Some(res) = accepted else {
            break;
        };
        let Ok((stream, _)) = res else {
            backoff.wait().await;
            continue;
        };
        backoff.reset();
        if !stream
            .peer_cred()
            .is_ok_and(|cred| cred.uid() == expected_uid)
        {
            tracing::warn!("rejected Unix IPC connection from unexpected UID");
            continue;
        }
        let Ok(slot) = Arc::clone(&slots).acquire_owned().await else {
            return Err(BistreError::new(DiagnosticKey::DaemonUnavailable));
        };
        spawn_connection(&engine, stream, &apps, &shutdown_notify, &stop_rx, slot);
    }
    drop(listener);
    drain_ipc_slots(&slots).await;
    Ok(())
}

/// Exponential backoff (50 ms -> 2 s) after failed accepts, so a persistent error cannot spin.
#[derive(Debug, Default)]
struct AcceptBackoff {
    failures: u32,
}

impl AcceptBackoff {
    async fn wait(&mut self) {
        self.failures = self.failures.saturating_add(1);
        let ms = 50_u64
            .saturating_mul(1_u64 << self.failures.min(6))
            .min(2_000);
        tracing::warn!(failures = self.failures, "IPC accept failed; backing off");
        tokio::time::sleep(Duration::from_millis(ms)).await;
    }

    fn reset(&mut self) {
        self.failures = 0;
    }
}

/// Retries transient named-pipe instance creation failures with exponential backoff before
/// surfacing `DaemonUnavailable`.
#[cfg(windows)]
async fn create_owner_only_pipe_with_retry(
    options: &tokio::net::windows::named_pipe::ServerOptions,
    endpoint: &str,
    security: &mut bistre_crypto::pipe_identity::OwnerOnlyPipeSecurity,
    backoff: &mut AcceptBackoff,
) -> BistreResult<tokio::net::windows::named_pipe::NamedPipeServer> {
    const MAX_PIPE_RETRIES: u32 = 5;
    for attempt in 0..=MAX_PIPE_RETRIES {
        match crate::power_win32::create_owner_only_pipe(options, endpoint, security) {
            Ok(pipe) => return Ok(pipe),
            Err(err) if attempt == MAX_PIPE_RETRIES => return Err(err),
            Err(_) => backoff.wait().await,
        }
    }
    Err(BistreError::new(DiagnosticKey::DaemonUnavailable))
}
