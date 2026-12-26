//! Runtime lifecycle, non-poisonable `parking_lot::RwLock` engine state,
//! and cancellation-tracked event stream access shared by `bistre-ffi`'s C-ABI FFI boundary.

use std::sync::{Arc, LazyLock};

#[cfg(feature = "in-process-engine")]
use bistre_core::{EngineClient, InProcessEngine, VaultKey};
#[cfg(any(feature = "in-process-engine", test))]
use bistre_protocol::EngineEvent;
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, SequencedEngineEvent};
use parking_lot::RwLock;
use serde_json::Value;
#[cfg(all(any(windows, target_os = "linux"), not(feature = "desktop-in-process")))]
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
    #[cfg(all(any(windows, target_os = "linux"), not(feature = "desktop-in-process")))]
    Sequenced(broadcast::Receiver<SequencedEngineEvent>),
    #[cfg(any(feature = "in-process-engine", test))]
    Plain(broadcast::Receiver<EngineEvent>),
}

impl EventReceiver {
    pub(crate) async fn recv(&mut self) -> Result<SequencedEngineEvent, RecvError> {
        match self {
            #[cfg(all(any(windows, target_os = "linux"), not(feature = "desktop-in-process")))]
            Self::Sequenced(rx) => rx.recv().await,
            #[cfg(any(feature = "in-process-engine", test))]
            Self::Plain(rx) => rx.recv().await.map(|event| SequencedEngineEvent {
                daemon_epoch: None,
                event_seq: None,
                event,
            }),
        }
    }

    pub(crate) fn try_recv(&mut self) -> Result<SequencedEngineEvent, TryRecvError> {
        match self {
            #[cfg(all(any(windows, target_os = "linux"), not(feature = "desktop-in-process")))]
            Self::Sequenced(rx) => rx.try_recv(),
            #[cfg(any(feature = "in-process-engine", test))]
            Self::Plain(rx) => rx.try_recv().map(|event| SequencedEngineEvent {
                daemon_epoch: None,
                event_seq: None,
                event,
            }),
        }
    }
}

#[cfg(test)]
pub(crate) struct TestEngineStub {
    pub(crate) fail_health: std::sync::atomic::AtomicBool,
    pub(crate) fail_shutdown: std::sync::atomic::AtomicBool,
    pub(crate) shutdown_calls: std::sync::atomic::AtomicUsize,
    pub(crate) events_tx: broadcast::Sender<EngineEvent>,
}

#[cfg(test)]
impl TestEngineStub {
    pub(crate) fn new(fail_health: bool, fail_shutdown: bool) -> Arc<Self> {
        let (events_tx, _) = broadcast::channel(16);
        Arc::new(Self {
            fail_health: std::sync::atomic::AtomicBool::new(fail_health),
            fail_shutdown: std::sync::atomic::AtomicBool::new(fail_shutdown),
            shutdown_calls: std::sync::atomic::AtomicUsize::new(0),
            events_tx,
        })
    }
}

#[derive(Clone)]
pub(crate) enum ActiveEngine {
    #[cfg(all(any(windows, target_os = "linux"), not(feature = "desktop-in-process")))]
    Ipc(Arc<bistre_ipc_client::raw_client::IpcRawClient>),
    #[cfg(feature = "in-process-engine")]
    InProcess {
        client: Arc<dyn EngineClient>,
        direct: Option<Arc<InProcessEngine>>,
    },
    #[cfg(test)]
    TestStub(Arc<TestEngineStub>),
}

impl ActiveEngine {
    pub(crate) async fn health_json(&self) -> BistreResult<String> {
        match self {
            #[cfg(all(any(windows, target_os = "linux"), not(feature = "desktop-in-process")))]
            Self::Ipc(client) => {
                if let Some(cached) = client.take_cached_health() {
                    return serde_json::to_string(&cached)
                        .map_err(|_| BistreError::new(DiagnosticKey::InternalError));
                }
                client.call_raw_json("health", "null").await
            }
            #[cfg(feature = "in-process-engine")]
            Self::InProcess { client, .. } => {
                let snap = client.health().await?;
                serde_json::to_string(&snap)
                    .map_err(|_| BistreError::new(DiagnosticKey::InternalError))
            }
            #[cfg(test)]
            Self::TestStub(stub) => {
                if stub.fail_health.load(std::sync::atomic::Ordering::SeqCst) {
                    Err(BistreError::with_detail(
                        DiagnosticKey::InternalError,
                        "forced_health_failure",
                    ))
                } else {
                    Ok(r#"{"status_key":"diag.ok"}"#.to_owned())
                }
            }
        }
    }

    pub(crate) async fn call_rpc_json(
        &self,
        method: &str,
        params_json: &str,
    ) -> BistreResult<String> {
        match self {
            #[cfg(all(any(windows, target_os = "linux"), not(feature = "desktop-in-process")))]
            Self::Ipc(client) => {
                let resp = client.call_raw_response(method, params_json).await?;
                if let Some(binary) = resp.binary_payload {
                    return match binary {
                        bistre_protocol::BinaryRpcPayload::Nodes(nodes) => {
                            crate::api::project_nodes_to_json(&nodes)
                        }
                        other => other.to_json_string(),
                    };
                }
                let raw = resp.payload.get();
                if !crate::api::needs_ui_projection(method) {
                    return Ok(raw.to_owned());
                }
                let mut result: Value = serde_json::from_str(raw)
                    .map_err(|_| BistreError::new(DiagnosticKey::InternalError))?;
                crate::api::project_ui_response(method, &mut result);
                serde_json::to_string(&result)
                    .map_err(|_| BistreError::new(DiagnosticKey::InternalError))
            }
            #[cfg(feature = "in-process-engine")]
            Self::InProcess { client, .. } => {
                let params: &serde_json::value::RawValue = serde_json::from_str(params_json)
                    .map_err(|_| {
                        BistreError::with_detail(DiagnosticKey::InvalidInput, "rpc_params")
                    })?;
                let raw = bistre_core::dispatch_engine_rpc(client.as_ref(), method, params).await?;
                if !crate::api::needs_ui_projection(method) {
                    return Ok(raw.get().to_owned());
                }
                let mut result: Value = serde_json::from_str(raw.get())
                    .map_err(|_| BistreError::new(DiagnosticKey::InternalError))?;
                crate::api::project_ui_response(method, &mut result);
                serde_json::to_string(&result)
                    .map_err(|_| BistreError::new(DiagnosticKey::InternalError))
            }
            #[cfg(test)]
            Self::TestStub(_) => {
                let _parsed: &serde_json::value::RawValue = serde_json::from_str(params_json)
                    .map_err(|_| {
                        BistreError::with_detail(DiagnosticKey::InvalidInput, "rpc_params")
                    })?;
                Err(BistreError::new(DiagnosticKey::InvalidInput))
            }
        }
    }

    pub(crate) async fn call_rpc_bin(
        &self,
        method: &str,
        params_json: &str,
    ) -> BistreResult<Vec<u8>> {
        match self {
            #[cfg(all(any(windows, target_os = "linux"), not(feature = "desktop-in-process")))]
            Self::Ipc(client) => {
                if !is_rpc_bin_method(method) {
                    return Err(BistreError::with_detail(
                        DiagnosticKey::InvalidInput,
                        "rpc_bin_method",
                    ));
                }
                let resp = client.call_raw_response(method, params_json).await?;
                extract_rpc_bin_payload(method, resp.binary_payload)
            }
            #[cfg(feature = "in-process-engine")]
            Self::InProcess { client, .. } => {
                dispatch_in_process_rpc_bin(client.as_ref(), method, params_json).await
            }
            #[cfg(test)]
            Self::TestStub(_) => Err(BistreError::new(DiagnosticKey::InvalidInput)),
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
            #[cfg(all(any(windows, target_os = "linux"), not(feature = "desktop-in-process")))]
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
            #[cfg(test)]
            Self::TestStub(_) => Err(BistreError::new(DiagnosticKey::InvalidInput)),
        }
    }

    pub(crate) async fn get_checkpoint_blob(
        &self,
        checkpoint_id: String,
    ) -> BistreResult<Option<Vec<u8>>> {
        match self {
            #[cfg(all(any(windows, target_os = "linux"), not(feature = "desktop-in-process")))]
            Self::Ipc(client) => {
                client
                    .call_opt_base64_bytes("get_checkpoint_blob", json!([checkpoint_id]))
                    .await
            }
            #[cfg(feature = "in-process-engine")]
            Self::InProcess { client, .. } => client.get_checkpoint_blob(checkpoint_id).await,
            #[cfg(test)]
            Self::TestStub(_) => Ok(None),
        }
    }

    pub(crate) async fn transcribe_dictation_audio(
        &self,
        wav_bytes: Vec<u8>,
    ) -> BistreResult<String> {
        match self {
            #[cfg(all(any(windows, target_os = "linux"), not(feature = "desktop-in-process")))]
            Self::Ipc(client) => client.transcribe_dictation_audio(&wav_bytes).await,
            #[cfg(feature = "in-process-engine")]
            Self::InProcess { client, .. } => client.transcribe_dictation_audio(wav_bytes).await,
            #[cfg(test)]
            Self::TestStub(_) => Err(BistreError::new(DiagnosticKey::InvalidInput)),
        }
    }

    pub(crate) fn subscribe_events(&self) -> EventReceiver {
        match self {
            #[cfg(all(any(windows, target_os = "linux"), not(feature = "desktop-in-process")))]
            Self::Ipc(client) => EventReceiver::Sequenced(client.subscribe_sequenced_events()),
            #[cfg(feature = "in-process-engine")]
            Self::InProcess { client, .. } => EventReceiver::Plain(client.subscribe_events()),
            #[cfg(test)]
            Self::TestStub(stub) => EventReceiver::Plain(stub.events_tx.subscribe()),
        }
    }

    pub(crate) fn reconnect_event_stream(&self) {
        match self {
            #[cfg(all(any(windows, target_os = "linux"), not(feature = "desktop-in-process")))]
            Self::Ipc(client) => client.reconnect_event_stream(),
            #[cfg(feature = "in-process-engine")]
            Self::InProcess { .. } => {}
            #[cfg(test)]
            Self::TestStub(_) => {}
        }
    }

    pub(crate) async fn shutdown(&self) -> BistreResult<()> {
        match self {
            #[cfg(all(any(windows, target_os = "linux"), not(feature = "desktop-in-process")))]
            Self::Ipc(client) => {
                client.shutdown().await;
                Ok(())
            }
            #[cfg(feature = "in-process-engine")]
            Self::InProcess { client, .. } => client.shutdown().await,
            #[cfg(test)]
            Self::TestStub(stub) => {
                stub.shutdown_calls
                    .fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                if stub.fail_shutdown.load(std::sync::atomic::Ordering::SeqCst) {
                    Err(BistreError::with_detail(
                        DiagnosticKey::InternalError,
                        "forced_shutdown_failure",
                    ))
                } else {
                    Ok(())
                }
            }
        }
    }
}

pub(crate) struct OpenedEngine {
    pub(crate) engine: ActiveEngine,
    #[cfg(all(any(windows, target_os = "linux"), feature = "in-process-engine"))]
    pub(crate) writer_lock: Option<bistre_ipc_client::locks::WriterLock>,
}

pub(crate) struct EventStreamHandle {
    pub(crate) rx: EventReceiver,
    pub(crate) shutdown_rx: watch::Receiver<bool>,
    pub(crate) cancel_rx: watch::Receiver<u64>,
    pub(crate) generation: u64,
}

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
    let engine = tokio::task::spawn_blocking(move || InProcessEngine::open(dir, key))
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
        let _wiped =
            tokio::task::spawn_blocking(move || bistre_core::data_wipe::run_pending(&wipe_dir))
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

#[cfg(all(any(windows, target_os = "linux"), not(feature = "desktop-in-process")))]
fn is_rpc_bin_method(method: &str) -> bool {
    matches!(
        method,
        "get_thread_render_projection"
            | "get_settings_projection"
            | "apply_setting_mutation"
            | "boot_snapshot"
            | "load_thread_snapshot"
            | "list_threads"
            | "list_tree_outline"
            | "list_nodes"
            | "list_nodes_window"
            | "list_nodes_window_around"
            | "list_pinned_nodes"
    )
}

#[cfg(any(
    all(any(windows, target_os = "linux"), not(feature = "desktop-in-process")),
    feature = "in-process-engine"
))]
fn encode_bin_slice<T>(
    items: &[T],
    encode: fn(&[T], &mut Vec<u8>) -> BistreResult<()>,
) -> BistreResult<Vec<u8>> {
    let mut out = Vec::new();
    encode(items, &mut out)?;
    Ok(out)
}

#[cfg(all(any(windows, target_os = "linux"), not(feature = "desktop-in-process")))]
pub(crate) fn extract_rpc_bin_payload(
    method: &str,
    payload: Option<bistre_protocol::BinaryRpcPayload>,
) -> BistreResult<Vec<u8>> {
    use bistre_protocol::BinaryRpcPayload;

    match (method, payload) {
        ("get_thread_render_projection", Some(BinaryRpcPayload::RenderProjectionBytes(bytes)))
        | ("get_settings_projection", Some(BinaryRpcPayload::SettingsProjectionBytes(bytes)))
        | ("apply_setting_mutation", Some(BinaryRpcPayload::SettingMutationResultBytes(bytes)))
        | ("boot_snapshot", Some(BinaryRpcPayload::BootSnapshotBytes(bytes)))
        | ("load_thread_snapshot", Some(BinaryRpcPayload::ThreadSnapshotBytes(bytes))) => Ok(bytes),
        ("list_threads", Some(BinaryRpcPayload::Threads(threads))) => {
            encode_bin_slice(&threads, bistre_protocol::encode_thread_summaries)
        }
        ("list_tree_outline", Some(BinaryRpcPayload::TreeOutline(outline))) => {
            encode_bin_slice(&outline, bistre_protocol::encode_tree_outline)
        }
        (
            "list_nodes" | "list_nodes_window" | "list_nodes_window_around" | "list_pinned_nodes",
            Some(BinaryRpcPayload::Nodes(nodes)),
        ) => encode_bin_slice(&nodes, bistre_protocol::encode_projected_nodes),
        (m, _) if is_rpc_bin_method(m) => Err(BistreError::with_detail(
            DiagnosticKey::InternalError,
            "rpc_bin_payload_mismatch",
        )),
        _ => Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "rpc_bin_method",
        )),
    }
}

#[cfg(feature = "in-process-engine")]
fn rpc_params_err(_err: serde_json::Error) -> BistreError {
    BistreError::with_detail(DiagnosticKey::InvalidInput, "rpc_params")
}

#[cfg(feature = "in-process-engine")]
async fn dispatch_in_process_rpc_bin(
    client: &dyn EngineClient,
    method: &str,
    params_json: &str,
) -> BistreResult<Vec<u8>> {
    match method {
        "get_thread_render_projection" => {
            let (req,): (bistre_protocol::RenderProjectionRequest,) =
                serde_json::from_str(params_json).map_err(rpc_params_err)?;
            let proj = client.get_thread_render_projection(req).await?;
            bistre_protocol::encode_render_projection(&proj)
        }
        "get_settings_projection" => {
            let proj = client.get_settings_projection().await?;
            bistre_protocol::encode_settings_projection(&proj)
        }
        "apply_setting_mutation" => {
            let (mutation,): (bistre_protocol::SettingMutation,) =
                serde_json::from_str(params_json).map_err(rpc_params_err)?;
            let res = client.apply_setting_mutation(mutation).await?;
            bistre_protocol::encode_setting_mutation_result(&res)
        }
        "boot_snapshot" => {
            let (node_window_limit,): (usize,) =
                serde_json::from_str(params_json).map_err(rpc_params_err)?;
            let snap = client.boot_snapshot(node_window_limit).await?;
            bistre_protocol::encode_boot_snapshot_ui(&snap)
        }
        "load_thread_snapshot" => {
            let (req,): (bistre_protocol::ThreadSnapshotRequest,) =
                serde_json::from_str(params_json).map_err(rpc_params_err)?;
            let snap = client.load_thread_snapshot(req).await?;
            bistre_protocol::encode_thread_snapshot_ui(&snap)
        }
        "list_threads" => {
            let (workspace_id,): (Option<String>,) =
                serde_json::from_str(params_json).map_err(rpc_params_err)?;
            let threads = client.list_threads(workspace_id).await?;
            encode_bin_slice(&threads, bistre_protocol::encode_thread_summaries)
        }
        "list_tree_outline" => {
            let (thread_id,): (String,) =
                serde_json::from_str(params_json).map_err(rpc_params_err)?;
            let outline = client.list_tree_outline(thread_id).await?;
            encode_bin_slice(&outline, bistre_protocol::encode_tree_outline)
        }
        "list_nodes" => {
            let (thread_id,): (String,) =
                serde_json::from_str(params_json).map_err(rpc_params_err)?;
            let nodes = client.list_nodes(thread_id).await?;
            encode_bin_slice(&nodes, bistre_protocol::encode_projected_nodes)
        }
        "list_nodes_window" => {
            let (thread_id, before_node_id, limit): (String, Option<String>, usize) =
                serde_json::from_str(params_json).map_err(rpc_params_err)?;
            let nodes = client
                .list_nodes_window(thread_id, before_node_id, limit)
                .await?;
            encode_bin_slice(&nodes, bistre_protocol::encode_projected_nodes)
        }
        "list_nodes_window_around" => {
            let (thread_id, anchor_node_id, before, after): (String, String, u32, u32) =
                serde_json::from_str(params_json).map_err(rpc_params_err)?;
            let nodes = client
                .list_nodes_window_around(thread_id, anchor_node_id, before, after)
                .await?;
            encode_bin_slice(&nodes, bistre_protocol::encode_projected_nodes)
        }
        "list_pinned_nodes" => {
            let (thread_id,): (String,) =
                serde_json::from_str(params_json).map_err(rpc_params_err)?;
            let nodes = client.list_pinned_nodes(thread_id).await?;
            encode_bin_slice(&nodes, bistre_protocol::encode_projected_nodes)
        }
        _ => Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "rpc_bin_method",
        )),
    }
}

#[cfg(all(
    test,
    any(windows, target_os = "linux"),
    not(feature = "desktop-in-process")
))]
mod rpc_bin_passthrough_tests {
    use bistre_protocol::{
        BinaryRpcPayload, DiagnosticKey, NodeRecord, NodeRole, ThreadMode, ThreadSummary,
        TreeOutlineNode, decode_projected_nodes, decode_thread_summaries, decode_tree_outline,
    };

    use super::{extract_rpc_bin_payload, is_rpc_bin_method};

    #[test]
    fn passes_through_matching_projection_bytes_and_fails_closed_otherwise() {
        let render_bytes = vec![1_u8, 2, 3, 4];
        let settings_bytes = vec![5_u8, 6, 7];
        let mutation_bytes = vec![8_u8, 9];

        assert_eq!(
            extract_rpc_bin_payload(
                "get_thread_render_projection",
                Some(BinaryRpcPayload::RenderProjectionBytes(
                    render_bytes.clone(),
                )),
            ),
            Ok(render_bytes)
        );
        assert_eq!(
            extract_rpc_bin_payload(
                "get_settings_projection",
                Some(BinaryRpcPayload::SettingsProjectionBytes(
                    settings_bytes.clone(),
                )),
            ),
            Ok(settings_bytes)
        );
        assert_eq!(
            extract_rpc_bin_payload(
                "apply_setting_mutation",
                Some(BinaryRpcPayload::SettingMutationResultBytes(
                    mutation_bytes.clone(),
                )),
            ),
            Ok(mutation_bytes)
        );
        let boot_bytes = vec![1, 2, 3, 4];
        let thread_snap_bytes = vec![1, 5, 6, 7];
        assert_eq!(
            extract_rpc_bin_payload(
                "boot_snapshot",
                Some(BinaryRpcPayload::BootSnapshotBytes(boot_bytes.clone())),
            ),
            Ok(boot_bytes)
        );
        assert_eq!(
            extract_rpc_bin_payload(
                "load_thread_snapshot",
                Some(BinaryRpcPayload::ThreadSnapshotBytes(
                    thread_snap_bytes.clone(),
                )),
            ),
            Ok(thread_snap_bytes)
        );
        assert!(is_rpc_bin_method("boot_snapshot"));
        assert!(is_rpc_bin_method("load_thread_snapshot"));
        assert!(
            extract_rpc_bin_payload(
                "boot_snapshot",
                Some(BinaryRpcPayload::ThreadSnapshotBytes(vec![1])),
            )
            .is_err()
        );
        assert!(
            extract_rpc_bin_payload(
                "load_thread_snapshot",
                Some(BinaryRpcPayload::BootSnapshotBytes(vec![1])),
            )
            .is_err()
        );

        let mismatch = extract_rpc_bin_payload(
            "get_thread_render_projection",
            Some(BinaryRpcPayload::SettingsProjectionBytes(vec![1])),
        );
        assert_eq!(
            mismatch
                .as_ref()
                .err()
                .map(|e| (e.key, e.detail_code.as_deref())),
            Some((
                DiagnosticKey::InternalError,
                Some("rpc_bin_payload_mismatch"),
            ))
        );

        let missing = extract_rpc_bin_payload("get_settings_projection", None);
        assert_eq!(
            missing
                .as_ref()
                .err()
                .map(|e| (e.key, e.detail_code.as_deref())),
            Some((
                DiagnosticKey::InternalError,
                Some("rpc_bin_payload_mismatch"),
            ))
        );

        let unknown = extract_rpc_bin_payload("health", None);
        assert_eq!(
            unknown
                .as_ref()
                .err()
                .map(|e| (e.key, e.detail_code.as_deref())),
            Some((DiagnosticKey::InvalidInput, Some("rpc_bin_method")))
        );
    }

    #[test]
    fn encodes_history_payloads_and_rejects_mismatches() -> Result<(), Box<dyn std::error::Error>> {
        let threads = vec![ThreadSummary {
            id: "t1".into(),
            workspace_id: "w1".into(),
            title: "Chat".into(),
            mode: ThreadMode::Act,
            topic: "general".into(),
            assistant_id: "default_assistant".into(),
            is_pinned: false,
            active_head_node_id: Some("n1".into()),
            provider_id_override: None,
            model_id_override: None,
            system_prompt_override: None,
            temperature_milli: None,
            max_output_tokens: None,
            top_p_milli: None,
            created_at_ms: 10,
            updated_at_ms: 20,
        }];
        let t_bytes = extract_rpc_bin_payload(
            "list_threads",
            Some(BinaryRpcPayload::Threads(threads.clone())),
        )?;
        assert_eq!(decode_thread_summaries(&t_bytes)?, threads);

        let outline = vec![TreeOutlineNode {
            id: "n1".into(),
            parent_id: None,
            role: NodeRole::User,
            preview: "hello".into(),
            created_at_ms: 10,
        }];
        let o_bytes = extract_rpc_bin_payload(
            "list_tree_outline",
            Some(BinaryRpcPayload::TreeOutline(outline.clone())),
        )?;
        assert_eq!(decode_tree_outline(&o_bytes)?, outline);

        let node = NodeRecord {
            id: "n1".into(),
            thread_id: "t1".into(),
            parent_id: None,
            role: NodeRole::Assistant,
            content: "reply".into(),
            provider_meta_json: Some(r#"{"truncated":true,"origin":"hidden"}"#.into()),
            created_at_ms: 30,
        };
        for method in [
            "list_nodes",
            "list_nodes_window",
            "list_nodes_window_around",
            "list_pinned_nodes",
        ] {
            let n_bytes =
                extract_rpc_bin_payload(method, Some(BinaryRpcPayload::Nodes(vec![node.clone()])))?;
            let decoded = decode_projected_nodes(&n_bytes)?;
            assert_eq!(decoded.len(), 1);
            let first = decoded.first().ok_or("missing projected node")?;
            assert!(first.truncated);
            assert_eq!(
                first.provider_meta_json.as_deref(),
                Some(r#"{"truncated":true}"#)
            );
        }

        let bad_nodes =
            extract_rpc_bin_payload("list_nodes", Some(BinaryRpcPayload::Threads(Vec::new())));
        assert_eq!(
            bad_nodes
                .as_ref()
                .err()
                .map(|e| (e.key, e.detail_code.as_deref())),
            Some((
                DiagnosticKey::InternalError,
                Some("rpc_bin_payload_mismatch"),
            ))
        );
        Ok(())
    }
}
