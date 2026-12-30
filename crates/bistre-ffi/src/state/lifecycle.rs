//! Global engine state registry, lifecycle bootstrap/teardown, and subscriber cancellation.

#[cfg(feature = "in-process-engine")]
use std::sync::Arc;
use std::sync::LazyLock;

#[cfg(feature = "in-process-engine")]
use bistre_core::{EngineClient, InProcessEngine, VaultKey};
use bistre_protocol::{BistreError, DiagnosticKey};
use parking_lot::{Mutex, RwLock};
use tokio::sync::{oneshot, watch};

use super::{ActiveEngine, EventReceiver, EventStreamHandle, OpenedEngine};
use crate::api::runtime_handler::TOKIO_RUNTIME;

pub(crate) type PrewarmBootResult = Result<(OpenedEngine, Vec<u8>), String>;

pub(crate) struct PrewarmedBoot {
    data_dir: String,
    node_window_limit: usize,
    rx: oneshot::Receiver<PrewarmBootResult>,
}

impl PrewarmedBoot {
    pub(crate) async fn wait(self) -> Result<PrewarmBootResult, oneshot::error::RecvError> {
        self.rx.await
    }

    pub(crate) async fn discard(mut self) {
        if let Ok(Ok((opened, _))) = self.rx.try_recv()
            && let Err(err) = opened.engine.shutdown().await
        {
            tracing::warn!(
                error = %ffi_err(err),
                "failed to shut down discarded prewarmed engine"
            );
        }
        drop(self.rx);
    }
}

#[derive(Default)]
struct EngineState {
    engine: Option<ActiveEngine>,
    shutdown_tx: Option<watch::Sender<bool>>,
    subscriber_gen: u64,
    subscriber_cancel_tx: Option<watch::Sender<u64>>,
    /// Pre-attached event receiver captured at `install_engine` to close the startup gap
    /// before Flutter invokes `subscribe_events`.
    initial_rx: Option<EventReceiver>,
}

static ENGINE: LazyLock<RwLock<EngineState>> =
    LazyLock::new(|| RwLock::new(EngineState::default()));
static PREWARMED_BOOT: LazyLock<Mutex<Option<PrewarmedBoot>>> = LazyLock::new(|| Mutex::new(None));
pub(crate) static LIFECYCLE_LOCK: LazyLock<tokio::sync::Mutex<()>> =
    LazyLock::new(|| tokio::sync::Mutex::new(()));

pub(crate) fn start_prewarm_boot_snapshot(
    data_dir: String,
    node_window_limit: usize,
) -> Result<(), String> {
    if data_dir.trim().is_empty() {
        return Err(format!("{}:data_dir", DiagnosticKey::InvalidInput.as_key()));
    }
    if ENGINE.read().engine.is_some() {
        return Ok(());
    }
    let rt = TOKIO_RUNTIME.as_ref().map_err(Clone::clone)?;
    let (tx, rx) = oneshot::channel::<PrewarmBootResult>();
    let dir_for_task = data_dir.clone();
    let previous = {
        let mut slot = PREWARMED_BOOT.lock();
        slot.replace(PrewarmedBoot {
            data_dir,
            node_window_limit,
            rx,
        })
    };
    if let Some(prev) = previous {
        rt.spawn(async move {
            prev.discard().await;
        });
    }
    rt.spawn(async move {
        let res = open_engine_with_boot_snapshot(&dir_for_task, None, node_window_limit).await;
        if let Err(Ok((opened, _))) = tx.send(res)
            && let Err(err) = opened.engine.shutdown().await
        {
            tracing::warn!(
                error = %ffi_err(err),
                "failed to shut down unconsumed prewarmed engine"
            );
        }
    });
    Ok(())
}

/// Consumes an already-completed prewarmed boot snapshot without blocking or spawning on Tokio.
/// Returns `None` immediately when prewarm is still in flight, mismatched, or an engine is already installed.
pub(crate) fn try_take_ready_prewarmed_boot_snapshot(
    data_dir: &str,
    node_window_limit: usize,
) -> Option<Vec<u8>> {
    if ENGINE.read().engine.is_some() {
        return None;
    }
    let Ok(_lifecycle) = LIFECYCLE_LOCK.try_lock() else {
        return None;
    };
    let mut slot = PREWARMED_BOOT.lock();
    let entry = slot.as_mut()?;
    if entry.data_dir != data_dir || entry.node_window_limit != node_window_limit {
        return None;
    }
    match entry.rx.try_recv() {
        Ok(Ok((opened, boot_bytes))) => {
            *slot = None;
            drop(slot);
            install_engine(opened);
            Some(boot_bytes)
        }
        Err(oneshot::error::TryRecvError::Empty) => None,
        Ok(Err(_)) | Err(oneshot::error::TryRecvError::Closed) => {
            *slot = None;
            None
        }
    }
}

pub(crate) fn take_prewarmed_boot_snapshot(
    data_dir: &str,
    vault_key_present: bool,
    node_window_limit: usize,
) -> (Option<PrewarmedBoot>, Option<PrewarmedBoot>) {
    let Some(entry) = PREWARMED_BOOT.lock().take() else {
        return (None, None);
    };
    if !vault_key_present
        && entry.data_dir == data_dir
        && entry.node_window_limit == node_window_limit
    {
        (Some(entry), None)
    } else {
        (None, Some(entry))
    }
}

#[cfg(test)]
pub(crate) fn store_prewarmed_boot_for_test(
    data_dir: String,
    node_window_limit: usize,
    rx: oneshot::Receiver<PrewarmBootResult>,
) {
    let _prev = PREWARMED_BOOT.lock().replace(PrewarmedBoot {
        data_dir,
        node_window_limit,
        rx,
    });
}

#[cfg(test)]
pub(crate) static TEST_ENGINE_SERIAL_LOCK: LazyLock<tokio::sync::Mutex<()>> =
    LazyLock::new(|| tokio::sync::Mutex::new(()));

pub(crate) fn ffi_err(err: BistreError) -> String {
    match err.detail_code {
        Some(detail) => format!("{}:{detail}", err.key.as_key()),
        None => err.key.as_key().to_owned(),
    }
}

pub(crate) fn current_engine() -> Result<ActiveEngine, String> {
    ENGINE
        .read()
        .engine
        .clone()
        .ok_or_else(|| DiagnosticKey::RuntimeNotInitialized.as_key().to_owned())
}

#[cfg(feature = "in-process-engine")]
pub(crate) fn current_in_process_direct() -> Option<Arc<InProcessEngine>> {
    match ENGINE.read().engine.as_ref() {
        Some(ActiveEngine::InProcess { direct, .. }) => direct.clone(),
        _ => None,
    }
}

#[cfg(feature = "in-process-engine")]
pub(crate) fn current_in_process_client() -> Option<Arc<dyn EngineClient>> {
    match ENGINE.read().engine.as_ref() {
        Some(ActiveEngine::InProcess { client, .. }) => Some(Arc::clone(client)),
        _ => None,
    }
}

pub(crate) fn current_event_stream() -> Result<EventStreamHandle, String> {
    let mut guard = ENGINE.write();
    let engine = guard
        .engine
        .clone()
        .ok_or_else(|| DiagnosticKey::RuntimeNotInitialized.as_key().to_owned())?;
    let shutdown_rx = guard
        .shutdown_tx
        .as_ref()
        .map(watch::Sender::subscribe)
        .ok_or_else(|| DiagnosticKey::RuntimeNotInitialized.as_key().to_owned())?;
    guard.subscriber_gen = guard.subscriber_gen.wrapping_add(1);
    let generation = guard.subscriber_gen;
    let cancel_tx = guard
        .subscriber_cancel_tx
        .as_ref()
        .ok_or_else(|| DiagnosticKey::RuntimeNotInitialized.as_key().to_owned())?;
    cancel_tx.send_modify(|g| *g = generation);
    let cancel_rx = cancel_tx.subscribe();
    let rx = match guard.initial_rx.take() {
        Some(buffered) => buffered,
        None => engine.subscribe_events(),
    };
    Ok(EventStreamHandle {
        rx,
        shutdown_rx,
        cancel_rx,
        generation,
    })
}

pub(crate) fn cancel_event_subscribers() {
    let mut guard = ENGINE.write();
    guard.subscriber_gen = guard.subscriber_gen.wrapping_add(1);
    let next_gen = guard.subscriber_gen;
    if let Some(tx) = guard.subscriber_cancel_tx.as_ref() {
        tx.send_modify(|g| *g = next_gen);
    }
}

pub(crate) fn install_engine(opened: OpenedEngine) {
    let (shutdown_tx, _) = watch::channel(false);
    let initial_rx = opened.engine.subscribe_events();
    let mut guard = ENGINE.write();
    guard.subscriber_gen = guard.subscriber_gen.wrapping_add(1);
    let (cancel_tx, _) = watch::channel(guard.subscriber_gen);
    guard.engine = Some(opened.engine);
    guard.shutdown_tx = Some(shutdown_tx);
    guard.subscriber_cancel_tx = Some(cancel_tx);
    guard.initial_rx = Some(initial_rx);
}

pub(crate) async fn retire_engine() -> Result<(), String> {
    let (previous, shutdown_tx) = {
        let mut guard = ENGINE.write();
        guard.initial_rx = None;
        guard.subscriber_cancel_tx = None;
        let prev = guard.engine.take();
        let tx = guard.shutdown_tx.take();
        (prev, tx)
    };
    if let Some(tx) = shutdown_tx {
        tx.send_modify(|v| *v = true);
    }
    match previous {
        Some(old) => old.shutdown().await.map_err(ffi_err),
        None => Ok(()),
    }
}

#[cfg(feature = "in-process-engine")]
async fn open_in_process_engine(
    data_dir: &str,
    key: Option<VaultKey>,
) -> Result<OpenedEngine, String> {
    let dir = data_dir.to_owned();
    let engine =
        bistre_core::task_spawn::spawn_blocking_erased(move || InProcessEngine::open(dir, key))
            .await
            .map_err(|_| DiagnosticKey::InternalError.as_key().to_owned())?
            .map_err(ffi_err)?;
    let client: Arc<dyn EngineClient> = Arc::clone(&engine) as Arc<dyn EngineClient>;
    Ok(OpenedEngine {
        engine: ActiveEngine::InProcess {
            client,
            direct: Some(engine),
        },
    })
}

pub(crate) async fn open_engine_with_boot_snapshot(
    data_dir: &str,
    vault_key: Option<Vec<u8>>,
    node_window_limit: usize,
) -> Result<(OpenedEngine, Vec<u8>), String> {
    #[cfg(any(windows, target_os = "linux"))]
    if vault_key.is_none() {
        let (client, boot_bytes) =
            bistre_ipc_client::raw_client::IpcRawClient::open_desktop_with_boot_snapshot(
                std::path::Path::new(data_dir),
                bistre_ipc_client::locks::bundled_daemon_exe(),
                node_window_limit,
            )
            .await
            .map_err(ffi_err)?;
        return Ok((
            OpenedEngine {
                engine: ActiveEngine::Ipc(client),
            },
            boot_bytes,
        ));
    }
    let opened = open_engine(data_dir, vault_key).await?;
    let params = format!("[{node_window_limit}]");
    match opened.engine.call_rpc_bin("boot_snapshot", &params).await {
        Ok(boot_bytes) => Ok((opened, boot_bytes)),
        Err(err) => {
            if let Err(shutdown_err) = opened.engine.shutdown().await {
                tracing::warn!(
                    error = %ffi_err(shutdown_err),
                    "failed candidate engine shutdown error after boot_snapshot failure"
                );
            }
            drop(opened);
            Err(ffi_err(err))
        }
    }
}

pub(crate) async fn open_engine(
    data_dir: &str,
    vault_key: Option<Vec<u8>>,
) -> Result<OpenedEngine, String> {
    #[cfg(feature = "in-process-engine")]
    bistre_core::register_allocator_reclaim_hook(crate::reclaim_allocator_memory);
    let vault_key = vault_key.map(zeroize::Zeroizing::new);
    #[cfg(feature = "in-process-engine")]
    if let Some(bytes) = vault_key {
        let key = VaultKey::from_slice(&bytes).map_err(ffi_err)?;
        return open_in_process_engine(data_dir, Some(key)).await;
    }
    #[cfg(not(feature = "in-process-engine"))]
    if vault_key.is_some() {
        return Err(format!(
            "{}:in_process_engine_disabled",
            DiagnosticKey::InvalidInput.as_key()
        ));
    }
    #[cfg(any(windows, target_os = "linux"))]
    {
        let client = bistre_ipc_client::raw_client::IpcRawClient::open_desktop(
            std::path::Path::new(data_dir),
            bistre_ipc_client::locks::bundled_daemon_exe(),
        )
        .await
        .map_err(ffi_err)?;
        Ok(OpenedEngine {
            engine: ActiveEngine::Ipc(client),
        })
    }
    #[cfg(all(not(any(windows, target_os = "linux")), feature = "in-process-engine"))]
    {
        let wipe_dir = std::path::PathBuf::from(data_dir);
        let _wiped = bistre_core::task_spawn::spawn_blocking_erased(move || {
            bistre_core::data_wipe::run_pending(&wipe_dir)
        })
        .await
        .map_err(|_| DiagnosticKey::InternalError.as_key().to_owned())?
        .map_err(ffi_err)?;
        let key = bistre_core::vault_key::resolve_vault_key(std::path::Path::new(data_dir)).await;
        open_in_process_engine(data_dir, key).await
    }
    #[cfg(all(
        not(any(windows, target_os = "linux")),
        not(feature = "in-process-engine")
    ))]
    {
        Err(format!(
            "{}:in_process_engine_disabled:{data_dir}",
            DiagnosticKey::InvalidInput.as_key()
        ))
    }
}

pub(crate) async fn wait_shutdown(rx: &mut watch::Receiver<bool>) {
    if *rx.borrow() {
        return;
    }
    while rx.changed().await.is_ok() {
        if *rx.borrow() {
            return;
        }
    }
}

pub(crate) async fn wait_subscriber_cancelled(rx: &mut watch::Receiver<u64>, generation: u64) {
    if *rx.borrow() != generation {
        return;
    }
    while rx.changed().await.is_ok() {
        if *rx.borrow() != generation {
            return;
        }
    }
}
