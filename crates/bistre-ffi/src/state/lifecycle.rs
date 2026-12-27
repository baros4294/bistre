//! Global engine state registry, lifecycle bootstrap/teardown, and subscriber cancellation.

#[cfg(feature = "in-process-engine")]
use std::sync::Arc;
use std::sync::LazyLock;

#[cfg(feature = "in-process-engine")]
use bistre_core::{EngineClient, InProcessEngine, VaultKey};
use bistre_protocol::{BistreError, DiagnosticKey};
use parking_lot::RwLock;
use tokio::sync::watch;

use super::{ActiveEngine, EventReceiver, EventStreamHandle, OpenedEngine};

#[derive(Default)]
struct EngineState {
    engine: Option<ActiveEngine>,
    #[cfg(all(any(windows, target_os = "linux"), feature = "in-process-engine"))]
    writer_lock: Option<bistre_ipc_client::locks::WriterLock>,
    shutdown_tx: Option<watch::Sender<bool>>,
    subscriber_gen: u64,
    subscriber_cancel_tx: Option<watch::Sender<u64>>,
    /// Pre-attached event receiver captured at `install_engine` to close the startup gap
    /// before Flutter invokes `subscribe_events`.
    initial_rx: Option<EventReceiver>,
}

static ENGINE: LazyLock<RwLock<EngineState>> =
    LazyLock::new(|| RwLock::new(EngineState::default()));
pub(crate) static LIFECYCLE_LOCK: LazyLock<tokio::sync::Mutex<()>> =
    LazyLock::new(|| tokio::sync::Mutex::new(()));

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
    #[cfg(all(any(windows, target_os = "linux"), feature = "in-process-engine"))]
    {
        guard.writer_lock = opened.writer_lock;
    }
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
    let res = match previous {
        Some(old) => old.shutdown().await.map_err(ffi_err),
        None => Ok(()),
    };
    #[cfg(all(any(windows, target_os = "linux"), feature = "in-process-engine"))]
    {
        drop(ENGINE.write().writer_lock.take());
    }
    res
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
        #[cfg(all(any(windows, target_os = "linux"), feature = "in-process-engine"))]
        writer_lock: None,
    })
}

pub(crate) async fn open_engine_with_boot_snapshot(
    data_dir: &str,
    vault_key: Option<Vec<u8>>,
    node_window_limit: usize,
) -> Result<(OpenedEngine, Vec<u8>), String> {
    #[cfg(all(any(windows, target_os = "linux"), not(feature = "desktop-in-process")))]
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
                #[cfg(feature = "in-process-engine")]
                writer_lock: None,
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
    #[cfg(all(any(windows, target_os = "linux"), not(feature = "desktop-in-process")))]
    {
        let client = bistre_ipc_client::raw_client::IpcRawClient::open_desktop(
            std::path::Path::new(data_dir),
            bistre_ipc_client::locks::bundled_daemon_exe(),
        )
        .await
        .map_err(ffi_err)?;
        Ok(OpenedEngine {
            engine: ActiveEngine::Ipc(client),
            #[cfg(feature = "in-process-engine")]
            writer_lock: None,
        })
    }
    #[cfg(all(any(windows, target_os = "linux"), feature = "desktop-in-process"))]
    {
        let desktop = bistre_core::daemon_launch::open_desktop_engine(
            std::path::Path::new(data_dir),
            bistre_ipc_client::locks::bundled_daemon_exe(),
        )
        .await
        .map_err(ffi_err)?;
        let (engine, lock) = desktop.into_parts();
        Ok(OpenedEngine {
            engine: ActiveEngine::InProcess {
                client: engine,
                direct: None,
            },
            writer_lock: lock,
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
