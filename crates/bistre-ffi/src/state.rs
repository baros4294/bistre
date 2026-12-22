//! Runtime lifecycle, non-poisonable `parking_lot::RwLock` engine state (`A-084`),
//! and cancellation-tracked event stream access shared by `bistre-ffi`'s FRB boundary.

use std::sync::{Arc, LazyLock};

#[cfg(feature = "in-process-engine")]
use bistre_core::{EngineClient, InProcessEngine, VaultKey};
#[cfg(feature = "in-process-engine")]
use bistre_protocol::EngineEvent;
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, SequencedEngineEvent};
use parking_lot::RwLock;
use serde_json::Value;
#[cfg(all(any(windows, target_os = "linux"), not(feature = "in-process-engine")))]
use serde_json::json;
use tokio::sync::{
    broadcast::{
        self,
        error::{RecvError, TryRecvError},
    },
    watch,
};

/// Unified broadcast receiver carrying optional daemon envelope metadata (`daemon_epoch`,
/// `event_seq`) on desktop IPC while adapting in-process streams with zero extra tasks.
pub(crate) enum EventReceiver {
    #[cfg(all(any(windows, target_os = "linux"), not(feature = "in-process-engine")))]
    Sequenced(broadcast::Receiver<SequencedEngineEvent>),
    #[cfg(feature = "in-process-engine")]
    Plain(broadcast::Receiver<EngineEvent>),
}

impl EventReceiver {
    pub(crate) async fn recv(&mut self) -> Result<SequencedEngineEvent, RecvError> {
        match self {
            #[cfg(all(any(windows, target_os = "linux"), not(feature = "in-process-engine")))]
            Self::Sequenced(rx) => rx.recv().await,
            #[cfg(feature = "in-process-engine")]
            Self::Plain(rx) => rx.recv().await.map(|event| SequencedEngineEvent {
                daemon_epoch: None,
                event_seq: None,
                event,
            }),
        }
    }

    pub(crate) fn try_recv(&mut self) -> Result<SequencedEngineEvent, TryRecvError> {
        match self {
            #[cfg(all(any(windows, target_os = "linux"), not(feature = "in-process-engine")))]
            Self::Sequenced(rx) => rx.try_recv(),
            #[cfg(feature = "in-process-engine")]
            Self::Plain(rx) => rx.try_recv().map(|event| SequencedEngineEvent {
                daemon_epoch: None,
                event_seq: None,
                event,
            }),
        }
    }
}

#[derive(Clone)]
pub(crate) enum ActiveEngine {
    #[cfg(all(any(windows, target_os = "linux"), not(feature = "in-process-engine")))]
    Ipc(Arc<bistre_ipc_client::raw_client::IpcRawClient>),
    #[cfg(feature = "in-process-engine")]
    InProcess {
        client: Arc<dyn EngineClient>,
        direct: Option<Arc<InProcessEngine>>,
    },
}

impl ActiveEngine {
    pub(crate) async fn health_json(&self) -> BistreResult<String> {
        match self {
            #[cfg(all(any(windows, target_os = "linux"), not(feature = "in-process-engine")))]
            Self::Ipc(client) => {
                if let Some(cached) = client.take_cached_health() {
                    return serde_json::to_string(&cached)
                        .map_err(|_| BistreError::new(DiagnosticKey::InternalError));
                }
                let payload = client.call_raw("health", Value::Null).await?;
                serde_json::to_string(&payload)
                    .map_err(|_| BistreError::new(DiagnosticKey::InternalError))
            }
            #[cfg(feature = "in-process-engine")]
            Self::InProcess { client, .. } => {
                let snap = client.health().await?;
                serde_json::to_string(&snap)
                    .map_err(|_| BistreError::new(DiagnosticKey::InternalError))
            }
        }
    }

    pub(crate) async fn call_raw(&self, method: &str, params: Value) -> BistreResult<Value> {
        match self {
            #[cfg(all(any(windows, target_os = "linux"), not(feature = "in-process-engine")))]
            Self::Ipc(client) => client.call_raw(method, params).await,
            #[cfg(feature = "in-process-engine")]
            Self::InProcess { client, .. } => {
                bistre_core::dispatch_engine_rpc(client.as_ref(), method, params).await
            }
        }
    }

    pub(crate) async fn synthesize_speech(
        &self,
        provider_id: String,
        model_id: String,
        text: String,
        voice: Option<String>,
    ) -> BistreResult<Vec<u8>> {
        match self {
            #[cfg(all(any(windows, target_os = "linux"), not(feature = "in-process-engine")))]
            Self::Ipc(client) => {
                client
                    .call_base64_bytes(
                        "synthesize_speech",
                        json!([provider_id, model_id, text, voice]),
                    )
                    .await
            }
            #[cfg(feature = "in-process-engine")]
            Self::InProcess { client, .. } => {
                client
                    .synthesize_speech(provider_id, model_id, text, voice)
                    .await
            }
        }
    }

    pub(crate) async fn get_checkpoint_blob(
        &self,
        checkpoint_id: String,
    ) -> BistreResult<Option<Vec<u8>>> {
        match self {
            #[cfg(all(any(windows, target_os = "linux"), not(feature = "in-process-engine")))]
            Self::Ipc(client) => {
                client
                    .call_opt_base64_bytes("get_checkpoint_blob", json!([checkpoint_id]))
                    .await
            }
            #[cfg(feature = "in-process-engine")]
            Self::InProcess { client, .. } => client.get_checkpoint_blob(checkpoint_id).await,
        }
    }

    pub(crate) async fn transcribe_dictation_audio(
        &self,
        wav_bytes: Vec<u8>,
    ) -> BistreResult<String> {
        match self {
            #[cfg(all(any(windows, target_os = "linux"), not(feature = "in-process-engine")))]
            Self::Ipc(client) => client.transcribe_dictation_audio(&wav_bytes).await,
            #[cfg(feature = "in-process-engine")]
            Self::InProcess { client, .. } => client.transcribe_dictation_audio(wav_bytes).await,
        }
    }

    pub(crate) fn subscribe_events(&self) -> EventReceiver {
        match self {
            #[cfg(all(any(windows, target_os = "linux"), not(feature = "in-process-engine")))]
            Self::Ipc(client) => EventReceiver::Sequenced(client.subscribe_sequenced_events()),
            #[cfg(feature = "in-process-engine")]
            Self::InProcess { client, .. } => EventReceiver::Plain(client.subscribe_events()),
        }
    }

    pub(crate) fn reconnect_event_stream(&self) {
        match self {
            #[cfg(all(any(windows, target_os = "linux"), not(feature = "in-process-engine")))]
            Self::Ipc(client) => client.reconnect_event_stream(),
            #[cfg(feature = "in-process-engine")]
            Self::InProcess { .. } => {}
        }
    }

    pub(crate) async fn shutdown(&self) -> BistreResult<()> {
        match self {
            #[cfg(all(any(windows, target_os = "linux"), not(feature = "in-process-engine")))]
            Self::Ipc(client) => {
                client.shutdown().await;
                Ok(())
            }
            #[cfg(feature = "in-process-engine")]
            Self::InProcess { client, .. } => client.shutdown().await,
        }
    }
}

#[derive(Default)]
struct EngineState {
    engine: Option<ActiveEngine>,
    #[cfg(all(any(windows, target_os = "linux"), feature = "in-process-engine"))]
    writer_lock: Option<bistre_ipc_client::locks::WriterLock>,
    shutdown_tx: Option<watch::Sender<bool>>,
    /// Pre-attached event receiver captured at `install_engine` to close the startup gap
    /// before Flutter invokes `subscribe_events` (`A-085`).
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
        None => None,
    }
}

#[cfg(feature = "in-process-engine")]
pub(crate) fn current_in_process_client() -> Option<Arc<dyn EngineClient>> {
    match ENGINE.read().engine.as_ref() {
        Some(ActiveEngine::InProcess { client, .. }) => Some(Arc::clone(client)),
        None => None,
    }
}

pub(crate) fn current_event_stream() -> Result<(EventReceiver, watch::Receiver<bool>), String> {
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
    let rx = match guard.initial_rx.take() {
        Some(buffered) => buffered,
        None => engine.subscribe_events(),
    };
    Ok((rx, shutdown_rx))
}

pub(crate) fn install_engine(engine: ActiveEngine) {
    let (shutdown_tx, _) = watch::channel(false);
    let initial_rx = engine.subscribe_events();
    let mut guard = ENGINE.write();
    guard.engine = Some(engine);
    guard.shutdown_tx = Some(shutdown_tx);
    guard.initial_rx = Some(initial_rx);
}

pub(crate) async fn retire_engine() -> Result<(), String> {
    let (previous, shutdown_tx) = {
        let mut guard = ENGINE.write();
        guard.initial_rx = None;
        let prev = guard.engine.take();
        let tx = guard.shutdown_tx.take();
        (prev, tx)
    };
    if let Some(tx) = shutdown_tx
        && tx.send(true).is_err()
    {
        tracing::debug!("FFI subscriber cancellation receiver already closed");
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

pub(crate) async fn open_engine(
    data_dir: &str,
    vault_key: Option<Vec<u8>>,
) -> Result<ActiveEngine, String> {
    let vault_key = vault_key.map(zeroize::Zeroizing::new);
    #[cfg(feature = "in-process-engine")]
    if let Some(bytes) = vault_key {
        let key = VaultKey::from_slice(&bytes).map_err(ffi_err)?;
        let dir = data_dir.to_owned();
        let engine = tokio::task::spawn_blocking(move || InProcessEngine::open(dir, Some(key)))
            .await
            .map_err(|_| DiagnosticKey::InternalError.as_key().to_owned())?
            .map_err(ffi_err)?;
        let client: Arc<dyn EngineClient> = Arc::clone(&engine) as Arc<dyn EngineClient>;
        return Ok(ActiveEngine::InProcess {
            client,
            direct: Some(engine),
        });
    }
    #[cfg(not(feature = "in-process-engine"))]
    if vault_key.is_some() {
        return Err(format!(
            "{}:in_process_engine_disabled",
            DiagnosticKey::InvalidInput.as_key()
        ));
    }
    #[cfg(all(any(windows, target_os = "linux"), not(feature = "in-process-engine")))]
    {
        let client = bistre_ipc_client::raw_client::IpcRawClient::open_desktop(
            std::path::Path::new(data_dir),
            bistre_ipc_client::locks::bundled_daemon_exe(),
        )
        .await
        .map_err(ffi_err)?;
        Ok(ActiveEngine::Ipc(client))
    }
    #[cfg(all(any(windows, target_os = "linux"), feature = "in-process-engine"))]
    {
        let desktop = bistre_core::daemon_launch::open_desktop_engine(
            std::path::Path::new(data_dir),
            bistre_ipc_client::locks::bundled_daemon_exe(),
        )
        .await
        .map_err(ffi_err)?;
        let (engine, lock) = desktop.into_parts();
        ENGINE.write().writer_lock = lock;
        Ok(ActiveEngine::InProcess {
            client: engine,
            direct: None,
        })
    }
    #[cfg(all(not(any(windows, target_os = "linux")), feature = "in-process-engine"))]
    {
        let wipe_dir = std::path::PathBuf::from(data_dir);
        let _wiped =
            tokio::task::spawn_blocking(move || bistre_core::data_wipe::run_pending(&wipe_dir))
                .await
                .map_err(|_| DiagnosticKey::InternalError.as_key().to_owned())?
                .map_err(ffi_err)?;
        let key = bistre_core::vault_key::resolve_vault_key(std::path::Path::new(data_dir)).await;
        let dir = data_dir.to_owned();
        let engine = tokio::task::spawn_blocking(move || InProcessEngine::open(dir, key))
            .await
            .map_err(|_| DiagnosticKey::InternalError.as_key().to_owned())?
            .map_err(ffi_err)?;
        let client: Arc<dyn EngineClient> = Arc::clone(&engine) as Arc<dyn EngineClient>;
        Ok(ActiveEngine::InProcess {
            client,
            direct: Some(engine),
        })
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
