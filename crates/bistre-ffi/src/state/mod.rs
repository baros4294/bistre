//! Runtime lifecycle, non-poisonable `parking_lot::RwLock` engine state,
//! and cancellation-tracked event stream access shared by `bistre-ffi`'s C-ABI FFI boundary.

mod lifecycle;
mod rpc_bin;
#[cfg(all(
    test,
    any(windows, target_os = "linux"),
    not(feature = "desktop-in-process")
))]
mod rpc_bin_tests;

use std::sync::Arc;

#[cfg(feature = "in-process-engine")]
use bistre_core::{EngineClient, InProcessEngine};
#[cfg(any(feature = "in-process-engine", test))]
use bistre_protocol::EngineEvent;
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, SequencedEngineEvent};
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

pub(crate) use self::lifecycle::*;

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
                    return binary.to_json_string();
                }
                let raw = resp.payload.get();
                hydrate_shell_from_rpc_json(method, params_json, raw);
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
                hydrate_shell_from_rpc_json(method, params_json, raw.get());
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
                if !rpc_bin::is_rpc_bin_method(method) {
                    return Err(BistreError::with_detail(
                        DiagnosticKey::InvalidInput,
                        "rpc_bin_method",
                    ));
                }
                let resp = client.call_raw_response(method, params_json).await?;
                rpc_bin::extract_rpc_bin_payload(method, resp.binary_payload)
            }
            #[cfg(feature = "in-process-engine")]
            Self::InProcess { client, .. } => {
                rpc_bin::dispatch_in_process_rpc_bin(client.as_ref(), method, params_json).await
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

fn hydrate_shell_from_rpc_json(method: &str, params_json: &str, raw_result: &str) {
    use bistre_protocol::{
        AgentRunRecord, AppSettings, AssistantRecord, ProviderProfile, ThreadSummary,
    };

    match method {
        "list_providers" => {
            if let Ok(providers) = serde_json::from_str::<Vec<ProviderProfile>>(raw_result) {
                crate::api::hydrate_shell_reducers_providers(&providers);
            }
        }
        "create_provider" | "update_provider" => {
            if let Ok(provider) = serde_json::from_str::<ProviderProfile>(raw_result) {
                crate::api::hydrate_shell_reducers_provider_upsert(&provider);
            }
        }
        "list_assistants" => {
            if let Ok(assistants) = serde_json::from_str::<Vec<AssistantRecord>>(raw_result) {
                crate::api::hydrate_shell_reducers_assistants(&assistants);
            }
        }
        "create_thread" | "update_thread" => {
            if let Ok(thread) = serde_json::from_str::<ThreadSummary>(raw_result) {
                crate::api::hydrate_shell_reducers_thread_upsert(
                    &thread,
                    method == "create_thread",
                );
            }
        }
        "delete_thread" => {
            if let Ok(args) = serde_json::from_str::<Vec<String>>(params_json)
                && let Some(thread_id) = args.first()
            {
                crate::api::hydrate_shell_reducers_thread_remove(thread_id);
            }
        }
        "get_settings" | "save_settings" => {
            if let Ok(settings) = serde_json::from_str::<AppSettings>(raw_result) {
                crate::api::hydrate_shell_reducers_settings(&settings);
            }
        }
        "list_agent_runs" => {
            if let Ok(runs) = serde_json::from_str::<Vec<AgentRunRecord>>(raw_result) {
                crate::api::hydrate_shell_reducers_runs(&runs);
            }
        }
        _ => {}
    }
}
